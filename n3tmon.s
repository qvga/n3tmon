# n3tmon.s - full-screen monitor for open ports, connections and traffic.
# Linux x86-64, no libc, raw system calls only. It only reads system state.
#
# Build:  as n3tmon.s -o n3tmon.o && ld -o n3tmon n3tmon.o
# Usage:  ./n3tmon [-d seconds]        (sudo shows every process)
#
# Data sources:
#   sockets and TCP byte counters   NETLINK_SOCK_DIAG (what ss uses)
#   socket -> process               /proc/PID/fd links, /proc/PID/comm
#   interface traffic               /proc/net/dev, /proc/net/route
#   processes                       /proc/PID/stat, /proc/PID/cmdline
#   processor, memory, uptime       /proc/stat, meminfo, loadavg, uptime
#
# GNU assembler, Intel syntax.
# Functions may change rax, rcx, rdx, rsi, rdi and r8-r11; others are kept.
# While a frame is drawn: r15 = output position, r14d = current column,
# r13d = first column that may not be written.

        .intel_syntax noprefix
        .include "common.s"

# ---------------------------------------------------------------- constants

        .equ O_DIRECTORY, 0x10000
        .equ TCGETS, 0x5401
        .equ TCSETSW, 0x5403
        .equ TIOCGWINSZ, 0x5413
        .equ SA_RESTORER, 0x04000000

        .equ PROTO_TCP, 6
        .equ PROTO_UDP, 17
        .equ AF_INET, 2
        .equ AF_INET6, 10
        .equ ST_TIME_WAIT, 6
        .equ ST_CLOSE, 7
        .equ ST_LISTEN, 10

        # One socket record.
        .equ R_COOKIE, 0                # kernel's unique socket id
        .equ R_FAMILY, 8
        .equ R_STATE, 9
        .equ R_PROTO, 10
        .equ R_SCOPE, 11
        .equ R_SPORT, 12
        .equ R_DPORT, 14
        .equ R_SADDR, 16
        .equ R_DADDR, 32
        .equ R_RQ, 48
        .equ R_WQ, 52
        .equ R_UID, 56
        .equ R_INODE, 60
        .equ R_RX, 64
        .equ R_TX, 72
        .equ R_RXRATE, 80
        .equ R_TXRATE, 88
        .equ R_PID, 96
        .equ R_RTT, 100                 # microseconds
        .equ R_SEEN, 104                # tick when first seen
        .equ R_FLAGS, 108
        .equ R_COMM, 112
        .equ R_HIST, 128                # last 16 activity levels, 4 bits each
        .equ R_IFINDEX, 136
        .equ R_NATIVE_FAMILY, 140       # before normalising IPv4-mapped addresses
        .equ R_NEXT_LISTENER, 144
        .equ R_CONNECTIONS, 152
        .equ R_SIZE, 256
        .equ MAX_SOCKS, 16384

        .equ F_LISTEN, 1
        .equ F_INBOUND, 2
        .equ F_TCP_INFO, 4

        # What an address belongs to.
        .equ SC_LOOP, 0
        .equ SC_PRIVATE, 1
        .equ SC_PUBLIC, 2
        .equ SC_ANY, 3

        # One network interface record.
        .equ I_NAME, 0
        .equ I_RX, 16
        .equ I_TX, 24
        .equ I_RXRATE, 32
        .equ I_TXRATE, 40
        .equ I_ERRS, 48
        .equ I_DEFAULT, 56
        .equ I_SIZE, 64
        .equ MAX_IFS, 64

        # One process record.
        .equ P_PID, 0
        .equ P_PPID, 4
        .equ P_UID, 8
        .equ P_THREADS, 12
        .equ P_START, 16                # with the pid, identifies the process
        .equ P_TICKS, 24                # processor time, in units of 10 ms
        .equ P_RSS, 32                  # resident memory in bytes
        .equ P_CPU, 40                  # tenths of a percent of one core
        .equ P_MEM, 44                  # tenths of a percent of all memory
        .equ P_HIST, 48                 # like R_HIST
        .equ P_SEEN, 56                 # proc_tick when first seen
        .equ P_STATE, 60
        .equ P_KTHREAD, 61
        .equ P_COMM, 64
        .equ P_SIZE, 80
        .equ UID_UNKNOWN, -1
        .equ MAX_PROCS, MAX_SOCKS       # both must fit in items
        .equ MAX_CPUS, 1024
        .equ MIN_PROC_MS, 200

        .equ V_CONNECTIONS, 0
        .equ V_PORTS, 1
        .equ V_INTERFACES, 2
        .equ V_PROCESSES, 3
        .equ VIEWS, 4

        .equ COOKIE_SLOTS, 32768
        .equ INODE_SLOTS, 65536
        .equ HIST, 512
        .equ NEW_TICKS, 5
        .equ MAX_ROWS, 200
        .equ MAX_COLS, 400
        .equ MIN_ROWS, 22
        .equ MIN_COLS, 80
        .equ MEDIUM_COLS, 92            # adds the activity column
        .equ WIDE_COLS, 122             # adds pid, service, user, ...
        .equ RESCAN_TICKS, 10
        .equ FILTER_MAX, 30
        .equ NLBUF_SIZE, 262144
        .equ FILEBUF_SIZE, 131072
        .equ DENTS_SIZE, 32768
        .equ OUTBUF_SIZE, 2097152

        .equ G_LOW1, 0x8196e2           # UTF-8 of the lower one eighth block;
                                        # +0x10000 for each further eighth
        .equ G_HLINE, 0x8094e2
        .equ G_HEAVY, 0x8194e2

        # Foreground colours: indexes into the palettes. BOLD can be added.
        .equ C_TEXT, 0
        .equ C_DIM, 1
        .equ C_BORDER, 2
        .equ C_WHITE, 3
        .equ C_RED, 4
        .equ C_ORANGE, 5
        .equ C_YELLOW, 6
        .equ C_GREEN, 7
        .equ C_TEAL, 8
        .equ C_CYAN, 9
        .equ C_BLUE, 10
        .equ C_PURPLE, 11
        .equ C_PINK, 12
        .equ C_DARK, 13
        .equ C_GRAD_DOWN, 16            # 8 steps
        .equ C_GRAD_UP, 24              # 8 steps
        .equ BOLD, 32

        # Backgrounds.
        .equ B_BASE, 0
        .equ B_ZEBRA, 1
        .equ B_SELECT, 2
        .equ B_BAR, 3
        .equ B_ACCENT, 4

# ------------------------------------------------------------------- macros

.macro sys nr
        mov     eax, \nr
        syscall
.endm

# say "text": print a constant string (ASCII and 3-byte UTF-8 characters).
.macro say text
        .pushsection .rodata
.Lsay\@:
        .asciz  "\text"
        .popsection
        lea     rsi, [rip + .Lsay\@]
        call    puts
.endm

.macro sayr text                        # the same, right-aligned in the field
        .pushsection .rodata
.Lsayr\@:
        .asciz  "\text"
        .popsection
        lea     rsi, [rip + .Lsayr\@]
        call    putr
.endm

.macro style color                      # foreground colour, on the current background
        mov     eax, \color
        call    set_style
.endm

.macro ground color                     # background for the following styles
        mov     dword ptr [rip + cur_ground], \color
.endm

.macro pal code
        .asciz  "\code"
        .balign 32
.endm

.macro field width                      # start the next fixed-width column
        mov     eax, \width
        call    field_start
.endm

.macro line row
        mov     eax, \row
        call    begin_line
.endm

.macro proc_state letter, color, name
        .ascii  "\letter"
        .byte   \color
        .asciz  "\name"
        .balign 16
.endm

.macro service port, risky, name
        .word   \port
        .byte   \risky
        .asciz  "\name"
        .balign 16
.endm

# --------------------------------------------------------------------- data

        .section .rodata

usage_msg:
        .ascii "Usage: n3tmon [-d seconds]\n"
        .ascii "Show connections, open ports, network traffic and processes. Read-only.\n\n"
        .ascii "  -d N  refresh every N seconds, 1 to 60 (default 1)\n"
        .ascii "  -h    show this help\n\n"
        .ascii "Run it with sudo to see the processes of all users.\n\n"
        .ascii "Keys: 1-4 or Tab    change view      Up Down PgUp PgDn  select\n"
        .ascii "      s  sort the list               l  hide or show local traffic\n"
        .ascii "      /  filter by any text          Esc  clear the filter\n"
        .ascii "      p  pause                       q  quit\n\n"
        .ascii "Limits:\n"
        .ascii "  The firewall is not examined. A port shown as open can still be blocked.\n"
        .ascii "  Service names are guessed from the port number.\n"
        .ascii "  The kernel counts bytes per connection for TCP only, not for UDP.\n"
        .ascii "  A connection that opens and closes between two refreshes is not seen.\n"
        .equ usage_len, . - usage_msg

tty_msg:        .ascii "n3tmon: standard input and output must be a terminal\n"
        .equ tty_len, . - tty_msg
nl_msg:         .ascii "n3tmon: cannot open a socket-diagnostics (netlink) socket\n"
        .equ nl_len, . - nl_msg

scr_enter:      .asciz "\033[?1049h\033[?25l\033[2J"
scr_leave:      .ascii "\033[0m\033[?25h\033[?1049l"
        .equ scr_leave_len, . - scr_leave
sync_on:        .asciz "\033[?2026h"
sync_off:       .asciz "\033[0m\033[?2026l"
clear_all:      .asciz "\033[0m\033[2J"

p_proc:         .asciz "/proc"
p_netdev:       .asciz "/proc/net/dev"
p_route:        .asciz "/proc/net/route"
p_passwd:       .asciz "/etc/passwd"
p_stat:         .asciz "/proc/stat"
p_meminfo:      .asciz "/proc/meminfo"
p_loadavg:      .asciz "/proc/loadavg"
p_uptime:       .asciz "/proc/uptime"
k_total:        .asciz "MemTotal:"
k_free:         .asciz "MemFree:"
k_available:    .asciz "MemAvailable:"
k_swap_total:   .asciz "SwapTotal:"
k_swap_free:    .asciz "SwapFree:"
s_empty:        .asciz ""
s_stat:         .asciz "stat"
s_status:       .asciz "status"
s_fd:           .asciz "/fd"
s_comm:         .asciz "/comm"
s_exe:          .asciz "/exe"
s_cmdline:      .asciz "/cmdline"
unit_letters:   .ascii " kMGTPE"

        .balign 8
state_names:
        .quad n0, n1, n2, n3, n4, n5, n6, n7, n8, n9, n10, n11, n3
n0:     .asciz "?"
n1:     .asciz "ESTAB"
n2:     .asciz "SYN-SENT"
n3:     .asciz "SYN-RECV"
n4:     .asciz "FIN-W1"
n5:     .asciz "FIN-W2"
n6:     .asciz "TIME-W"
n7:     .asciz "CLOSE"
n8:     .asciz "CLOSE-W"
n9:     .asciz "LAST-ACK"
n10:    .asciz "LISTEN"
n11:    .asciz "CLOSING"

header_fns:     .quad conn_header, port_header, iface_header, proc_header
row_fns:        .quad conn_row, port_row, iface_row, proc_row

        # Process state: letter, colour, description. Ends with letter 0.
        .balign 16
proc_states:
        proc_state "R", C_GREEN, "running"
        proc_state "S", C_DIM, "sleeping"
        proc_state "D", C_RED, "disk wait"
        proc_state "Z", C_RED, "zombie"
        proc_state "T", C_ORANGE, "stopped"
        proc_state "t", C_ORANGE, "traced"
        proc_state "I", C_BORDER, "idle"
        .byte   0, C_DIM
        .asciz  "unknown"

        # Port, 1 = should rarely be reachable from other computers, name.
        .balign 16
services:
        service 20, 1, "ftp-data"
        service 21, 1, "ftp"
        service 22, 0, "ssh"
        service 23, 1, "telnet"
        service 25, 0, "smtp"
        service 53, 0, "dns"
        service 67, 0, "dhcp"
        service 68, 0, "dhcp"
        service 69, 1, "tftp"
        service 80, 0, "http"
        service 110, 0, "pop3"
        service 111, 1, "rpcbind"
        service 123, 0, "ntp"
        service 137, 1, "netbios"
        service 138, 1, "netbios"
        service 139, 1, "netbios"
        service 143, 0, "imap"
        service 161, 1, "snmp"
        service 389, 1, "ldap"
        service 443, 0, "https"
        service 445, 1, "smb"
        service 465, 0, "smtps"
        service 514, 1, "syslog"
        service 587, 0, "submission"
        service 631, 0, "ipp"
        service 853, 0, "dns-tls"
        service 873, 1, "rsync"
        service 993, 0, "imaps"
        service 995, 0, "pop3s"
        service 1433, 1, "mssql"
        service 1883, 1, "mqtt"
        service 1900, 0, "ssdp"
        service 2049, 1, "nfs"
        service 2375, 1, "docker"
        service 2376, 1, "docker-tls"
        service 3306, 1, "mysql"
        service 3389, 1, "rdp"
        service 5353, 0, "mdns"
        service 5355, 0, "llmnr"
        service 5432, 1, "postgresql"
        service 5672, 1, "amqp"
        service 5900, 1, "vnc"
        service 6000, 1, "x11"
        service 6379, 1, "redis"
        service 8080, 0, "http-alt"
        service 8443, 0, "https-alt"
        service 9200, 1, "elastic"
        service 11211, 1, "memcached"
        service 27017, 1, "mongodb"
        service 51820, 0, "wireguard"
        .word 0

        # Palettes: 32 foregrounds, then 5 backgrounds, 32 bytes each.
        .balign 32
palette_true:
        .irp    c, "205;214;244", "118;126;160", "62;69;106", "255;255;255"
        pal     "38;2;\c"
        .endr
        .irp    c, "255;92;122", "255;158;100", "249;216;110", "120;220;140"
        pal     "38;2;\c"
        .endr
        .irp    c, "90;220;205", "100;200;255", "122;162;255", "187;154;247"
        pal     "38;2;\c"
        .endr
        .irp    c, "255;121;198", "16;18;30", "0;0;0", "0;0;0"
        pal     "38;2;\c"
        .endr
        .irp    c, "38;120;150", "42;150;175", "50;178;196", "70;203;215"
        pal     "38;2;\c"
        .endr
        .irp    c, "95;220;228", "130;233;235", "170;244;232", "215;255;238"
        pal     "38;2;\c"
        .endr
        .irp    c, "125;66;150", "155;76;165", "187;88;172", "216;102;172"
        pal     "38;2;\c"
        .endr
        .irp    c, "240;122;162", "255;147;147", "255;177;130", "255;212;130"
        pal     "38;2;\c"
        .endr
        .irp    c, "16;18;30", "21;24;39", "46;54;92", "30;34;58", "122;162;255"
        pal     "48;2;\c"
        .endr
palette_256:
        .irp    c, 253, 245, 240, 231, 204, 215, 221, 114, 80, 81, 111, 141, 212, 234, 16, 16
        pal     "38;5;\c"
        .endr
        .irp    c, 30, 31, 37, 44, 80, 86, 122, 158, 90, 96, 133, 169, 205, 210, 216, 222
        pal     "38;5;\c"
        .endr
        .irp    c, 234, 235, 60, 237, 111
        pal     "48;5;\c"
        .endr

        # Colour for activity level 0-8, and for process names.
level_colors:   .byte C_BORDER, C_BLUE, C_BLUE, C_CYAN, C_TEAL, C_GREEN
                .byte C_YELLOW, C_ORANGE, C_RED
name_colors:    .byte C_CYAN, C_BLUE, C_PURPLE, C_PINK, C_GREEN, C_TEAL
                .byte C_YELLOW, C_ORANGE
state_colors:   .byte C_DIM, C_GREEN, C_ORANGE, C_ORANGE, C_DIM, C_DIM, C_DIM
                .byte C_DIM, C_YELLOW, C_DIM, C_BLUE, C_DIM, C_ORANGE
env_color:      .asciz "COLORTERM="

        .data
        .balign 8
palette:        .quad palette_256
        # struct sigaction: handler, flags, restorer, mask
act_quit:       .quad on_quit_signal, SA_RESTORER, sig_restorer, 0
act_winch:      .quad on_winch, SA_RESTORER, sig_restorer, 0

        # nlmsghdr + inet_diag_req_v2, asking for all states and tcp_info.
nl_req:         .long 72
                .word 20, 0x301         # SOCK_DIAG_BY_FAMILY, REQUEST | DUMP
                .long 1, 0
nl_family:      .byte 0
nl_proto:       .byte 0
                .byte 2, 0
                .long 0xffffffff
                .skip 48

        # nlmsghdr + inet_diag_req, the older request. One of these returns
        # IPv4 and IPv6 together, so the kernel walks its table only once.
nl_req_tcp:     .long 76
                .word 18, 0x301         # TCPDIAG_GETSOCK
                .long 1, 0
                .byte 0, 0, 0, 2
                .skip 48
                .long 0xffffffff, 0
        .balign 8
interval_ms:    .quad 1000
recs_cur:       .quad recs_a
recs_prev:      .quad recs_b
proc_cur:       .quad procs_a
proc_prev:      .quad procs_b

        .bss
        .balign 16
recs_a:         .skip MAX_SOCKS * R_SIZE
recs_b:         .skip MAX_SOCKS * R_SIZE
procs_a:        .skip MAX_PROCS * P_SIZE
procs_b:        .skip MAX_PROCS * P_SIZE
ifs_cur:        .skip MAX_IFS * I_SIZE
ifs_prev:       .skip MAX_IFS * I_SIZE
items:          .skip MAX_SOCKS * 24    # sort key, cookie, record address
cookie_hash:    .skip COOKIE_SLOTS * 4  # index into recs_prev, plus one
inode_hash:     .skip INODE_SLOTS * 8   # inode, pid
listen_map:     .skip 131072 * 8        # listener chains by protocol and port
hist_rx:        .skip HIST * 8
hist_tx:        .skip HIST * 8
hist_cpu:       .skip HIST * 8          # tenths of a percent
hist_mem:       .skip HIST * 8
cpu_times:      .skip (MAX_CPUS + 1) * 16       # busy and total ticks
cpu_load:       .skip (MAX_CPUS + 1) * 4        # tenths; all cores, then each
nproc:          .skip 8
proc_end:       .skip 8                 # where the next record goes
proc_ms:        .skip 8
proc_dt:        .skip 8
merge_next:     .skip 8                 # position in the previous snapshot
merge_end:      .skip 8
mem_total:      .skip 8                 # these are in kilobytes
mem_used:       .skip 8
mem_cache:      .skip 8
mem_free:       .skip 8
swap_total:     .skip 8
swap_used:      .skip 8
uptime:         .skip 8                 # seconds
load_text:      .skip 32
proc_tick:      .skip 4
proc_sort:      .skip 4                 # 0 CPU, 1 memory, 2 pid, 3 name
ncpu:           .skip 4
ncur:           .skip 8
nprev:          .skip 8
nif:            .skip 8
nifprev:        .skip 8
nitems:         .skip 8
ninodes:        .skip 8                 # sockets whose process is still unknown
last_ms:        .skip 8
dt_ms:          .skip 8
tick:           .skip 8
hist_len:       .skip 8                 # samples stored so far, not wrapped
rate_rx:        .skip 8
rate_tx:        .skip 8
sel:            .skip 8
sel_cookie:     .skip 8                 # 0 = stay on the first row
top:            .skip 8
fld_end:        .skip 8
ts:             .skip 16
port_counts:    .skip 16                # by scope
conn_counts:    .skip 16                # by scope
nl_fd:          .skip 4
euid:           .skip 4
rows:           .skip 4
cols:           .skip 4
view:           .skip 4                 # one of V_*
sort_mode:      .skip 4                 # 0 traffic, 1 process, 2 remote port
hide_local:     .skip 4
paused:         .skip 4
diag_failed:    .skip 4
cur_ground:     .skip 4
last_style:     .skip 4                 # style in effect in the terminal
edge:           .skip 4                 # first column after the current panel
graph_rows:     .skip 4
list_top:       .skip 4                 # screen row of the first list entry
list_rows:      .skip 4
force_scan:     .skip 4
scanned:        .skip 4
typing:         .skip 4                 # 1 = keys go to the filter
filter_len:     .skip 4
raw_active:     .skip 4
winsz:          .skip 8
pollfd:         .skip 8
filter:         .skip FILTER_MAX + 2
start_us:       .skip 8
cost_us:        .skip 8
matchbuf:       .skip 4096
termios_old:    .skip 64
termios_raw:    .skip 64
uts:            .skip 400
keys:           .skip 64
pathbuf:        .skip 64
linkbuf:        .skip 1024
passwd:         .skip FILEBUF_SIZE
filebuf:        .skip FILEBUF_SIZE
dents_proc:     .skip DENTS_SIZE
dents_fd:       .skip DENTS_SIZE
nlbuf:          .skip NLBUF_SIZE
outbuf:         .skip OUTBUF_SIZE

# ----------------------------------------------------- start, loop and keys

        .text
        .globl _start
_start:
        lea     rbx, [rsp + 16]         # argv[1]
.Larg:
        mov     rsi, [rbx]
        test    rsi, rsi
        jz      .Largs_done
        add     rbx, 8
        cmp     byte ptr [rsi], '-'
        jne     usage_error
        cmp     byte ptr [rsi + 1], 0
        je      usage_error
        cmp     byte ptr [rsi + 2], 0
        jne     usage_error
        cmp     byte ptr [rsi + 1], 'h'
        je      usage_ok
        cmp     byte ptr [rsi + 1], 'd'
        jne     usage_error
        mov     rsi, [rbx]
        test    rsi, rsi
        jz      usage_error
        add     rbx, 8
        # Bound each prefix so a long argument cannot wrap into 1..60.
        xor     eax, eax
.Ldelay:
        movzx   edx, byte ptr [rsi]
        sub     edx, '0'
        cmp     edx, 9
        ja      usage_error
        imul    eax, eax, 10
        add     eax, edx
        cmp     eax, 60
        ja      usage_error
        inc     rsi
        cmp     byte ptr [rsi], 0
        jne     .Ldelay
        test    eax, eax
        jz      usage_error
        imul    rax, rax, 1000
        mov     [rip + interval_ms], rax
        jmp     .Larg

.Largs_done:
        # rbx points at the 0 that ends argv; the environment follows it.
.Lenv:
        add     rbx, 8
        mov     rsi, [rbx]
        test    rsi, rsi
        jz      .Lenv_done
        lea     rdi, [rip + env_color]
        mov     ecx, 10
        repe cmpsb
        jne     .Lenv
        mov     eax, [rsi]
        cmp     eax, 0x65757274         # "true"color
        je      .Ltrue_color
        cmp     eax, 0x69623432         # "24bi"t
        jne     .Lenv
.Ltrue_color:
        lea     rax, [rip + palette_true]
        mov     [rip + palette], rax
.Lenv_done:
        xor     edi, edi
        mov     esi, TCGETS
        lea     rdx, [rip + termios_old]
        sys     SYS_ioctl
        test    rax, rax
        js      no_tty
        call    get_winsize
        test    rax, rax
        js      no_tty

        mov     edi, 16                 # AF_NETLINK, SOCK_RAW, SOCK_DIAG
        mov     esi, 3
        mov     edx, 4
        sys     SYS_socket
        test    rax, rax
        js      no_netlink
        mov     [rip + nl_fd], eax

        sys     SYS_geteuid
        mov     [rip + euid], eax
        lea     rdi, [rip + uts]
        sys     SYS_uname
        lea     rdi, [rip + p_passwd]
        lea     rsi, [rip + passwd]
        call    read_file

        # Restore the terminal on every signal that would end the program.
        lea     rsi, [rip + act_quit]
        mov     edi, 1                  # SIGHUP
        call    set_signal
        mov     edi, 2                  # SIGINT
        call    set_signal
        mov     edi, 3                  # SIGQUIT
        call    set_signal
        mov     edi, 11                 # SIGSEGV
        call    set_signal
        mov     edi, 15                 # SIGTERM
        call    set_signal
        lea     rsi, [rip + act_winch]
        mov     edi, 28                 # SIGWINCH
        call    set_signal

        call    raw_mode
        lea     rsi, [rip + scr_enter]
        lea     r15, [rip + outbuf]
        call    raw
        call    flush_frame

.Ltick:
        call    now_us
        mov     [rip + start_us], rax
        call    sample
        call    build_list
        call    render
        call    now_us
        sub     rax, [rip + start_us]
        mov     [rip + cost_us], rax    # shown in the next frame
        jmp     .Lwait
.Lredraw:
        call    build_list
        call    render
.Lwait:
        mov     rdx, -1                 # paused: wait for a key only
        cmp     dword ptr [rip + paused], 0
        jne     .Lpoll
        call    now_ms
        mov     rdx, [rip + last_ms]
        cmp     qword ptr [rip + tick], 1
        jne     .Lfull_interval
        add     rdx, 300                # get the first rates quickly
        jmp     .Lhave_deadline
.Lfull_interval:
        add     rdx, [rip + interval_ms]
.Lhave_deadline:
        sub     rdx, rax
        jg      .Lpoll
        xor     edx, edx                # still service keys when overdue
.Lpoll:
        lea     rdi, [rip + pollfd]
        mov     dword ptr [rdi], 0
        mov     dword ptr [rdi + 4], 1  # POLLIN
        mov     esi, 1
        sys     SYS_poll
        cmp     rax, -EINTR             # the window was resized
        je      .Lredraw
        test    rax, rax
        js      quit
        jz      .Ltick
        xor     edi, edi
        lea     rsi, [rip + keys]
        mov     edx, 32
        sys     SYS_read
        cmp     rax, -EINTR
        je      .Lredraw
        test    rax, rax
        jle     quit                    # the terminal is gone
        lea     rsi, [rip + keys]
        mov     byte ptr [rsi + rax], 0
        call    handle_keys
        jmp     .Lredraw

quit:
        xor     ebx, ebx
quit_status:
        call    leave_screen
        mov     edi, ebx
        sys     SYS_exit

on_quit_signal:
        lea     ebx, [rdi + 128]
        jmp     quit_status
on_winch:
        ret
sig_restorer:
        sys     SYS_rt_sigreturn

usage_ok:
        mov     edi, 1
        xor     ebx, ebx
        jmp     .Lusage
usage_error:
        mov     edi, 2
        mov     ebx, 1
.Lusage:
        lea     rsi, [rip + usage_msg]
        mov     edx, offset usage_len
        jmp     .Lmessage_exit
no_tty:
        lea     rsi, [rip + tty_msg]
        mov     edx, offset tty_len
        jmp     .Lfatal
no_netlink:
        lea     rsi, [rip + nl_msg]
        mov     edx, offset nl_len
.Lfatal:
        mov     edi, 2
        mov     ebx, 1
.Lmessage_exit:
        sys     SYS_write
        mov     edi, ebx
        sys     SYS_exit

# handle_keys: act on the NUL-terminated input at rsi.
handle_keys:
        push    rbx
        mov     rbx, rsi
.Lkey:
        movzx   eax, byte ptr [rbx]
        inc     rbx
        test    eax, eax
        jz      .Lkeys_done
        cmp     eax, 27
        je      .Lescape
        cmp     dword ptr [rip + typing], 0
        jne     .Ltype
        cmp     eax, '/'
        je      .Lkey_filter
        cmp     eax, 'q'
        je      quit
        cmp     eax, 3                  # Ctrl-C
        je      quit
        cmp     eax, 'k'
        je      .Lkey_up
        cmp     eax, 'j'
        je      .Lkey_down
        cmp     eax, 9
        je      .Lkey_next_view
        cmp     eax, 'p'
        je      .Lkey_pause
        cmp     eax, ' '
        je      .Lkey_pause
        cmp     eax, 'l'
        je      .Lkey_local
        cmp     eax, 's'
        je      .Lkey_sort
        sub     eax, '1'
        cmp     eax, VIEWS - 1
        ja      .Lkey
.Lset_view:
        mov     [rip + view], eax
        cmp     eax, V_PROCESSES
        jne     .Lkey_home
        call    sample_procs            # do not wait for the next refresh
.Lkey_home:
        mov     qword ptr [rip + sel], 0
        mov     qword ptr [rip + sel_cookie], 0
        mov     qword ptr [rip + top], 0
        call    build_list              # later keys use the new list
        jmp     .Lkey

.Lkey_filter:
        mov     dword ptr [rip + typing], 1
        jmp     .Lkey
.Ltype:
        cmp     eax, 3
        je      quit
        mov     ecx, [rip + filter_len]
        lea     rdx, [rip + filter]
        cmp     eax, 13                 # Enter keeps the filter
        je      .Ltype_end
        cmp     eax, 127
        je      .Ltype_erase
        cmp     eax, 8
        je      .Ltype_erase
        cmp     eax, 0x20
        jb      .Lkey
        cmp     eax, 0x7f
        ja      .Lkey
        cmp     ecx, FILTER_MAX
        jae     .Lkey
        call    fold_case
        mov     [rdx + rcx], al
        inc     ecx
.Ltype_store:
        mov     byte ptr [rdx + rcx], 0
        mov     [rip + filter_len], ecx
        jmp     .Lkey_home
.Ltype_erase:
        sub     ecx, 1
        jnc     .Ltype_store
        jmp     .Lkey
.Ltype_end:
        mov     dword ptr [rip + typing], 0
        jmp     .Lkey
.Lescape_alone:
        mov     dword ptr [rip + typing], 0
        xor     ecx, ecx
        lea     rdx, [rip + filter]
        jmp     .Ltype_store

.Lescape:
        movzx   eax, byte ptr [rbx]
        test    eax, eax
        jz      .Lescape_alone
        cmp     eax, '['
        je      .Lcsi
        cmp     eax, 'O'
        jne     .Lescape_alone
.Lcsi:
        inc     rbx
        movzx   eax, byte ptr [rbx]
        test    eax, eax
        jz      .Lkeys_done
        inc     rbx
        cmp     eax, 'A'
        je      .Lkey_up
        cmp     eax, 'B'
        je      .Lkey_down
        cmp     eax, 'C'
        je      .Lkey_next_view
        cmp     eax, 'D'
        je      .Lkey_prev_view
        cmp     eax, 'H'
        je      .Lkey_home
        cmp     eax, 'F'
        je      .Lkey_end
        cmp     eax, '9'                # letters end a sequence
        ja      .Lkey
.Lcsi_skip:                             # numbered sequence: find its end
        movzx   edx, byte ptr [rbx]
        test    edx, edx
        jz      .Lkeys_done
        inc     rbx
        cmp     edx, '@'
        jb      .Lcsi_skip
        cmp     edx, '~'
        jne     .Lkey
        cmp     eax, '5'
        je      .Lkey_pgup
        cmp     eax, '6'
        je      .Lkey_pgdn
        cmp     eax, '1'
        je      .Lkey_home
        cmp     eax, '4'
        je      .Lkey_end
        jmp     .Lkey

.Lkey_up:
        mov     rax, -1
        jmp     .Lkey_move
.Lkey_down:
        mov     eax, 1
        jmp     .Lkey_move
.Lkey_pgup:
        mov     eax, [rip + list_rows]
        neg     rax
        jmp     .Lkey_move
.Lkey_pgdn:
        mov     eax, [rip + list_rows]
        jmp     .Lkey_move
.Lkey_end:
        mov     eax, MAX_SOCKS
.Lkey_move:
        add     rax, [rip + sel]
        call    select_row
        jmp     .Lkey

.Lkey_next_view:
        mov     eax, [rip + view]
        inc     eax
        cmp     eax, VIEWS
        jb      .Lset_view
        xor     eax, eax
        jmp     .Lset_view
.Lkey_prev_view:
        mov     eax, [rip + view]
        sub     eax, 1
        jnc     .Lset_view
        mov     eax, VIEWS - 1
        jmp     .Lset_view
.Lkey_pause:
        xor     dword ptr [rip + paused], 1
        jnz     .Lkey
        cmp     dword ptr [rip + view], V_PROCESSES
        jne     .Lkey
        cmp     dword ptr [rip + proc_tick], 0
        jne     .Lkey
        call    sample_procs            # first visit was while paused
        call    build_list
        jmp     .Lkey
.Lkey_local:
        cmp     dword ptr [rip + view], V_PORTS
        ja      .Lkey
        xor     dword ptr [rip + hide_local], 1
        jmp     .Lkey_home
.Lkey_sort:
        cmp     dword ptr [rip + view], V_PROCESSES
        jne     2f
        mov     eax, [rip + proc_sort]
        inc     eax
        and     eax, 3
        mov     [rip + proc_sort], eax
        jmp     .Lkey_home
2:      cmp     dword ptr [rip + view], V_CONNECTIONS
        jne     .Lkey
        mov     eax, [rip + sort_mode]
        inc     eax
        cmp     eax, 3
        jb      .Lsort_ok
        xor     eax, eax
.Lsort_ok:
        mov     [rip + sort_mode], eax
        jmp     .Lkey_home
.Lkeys_done:
        pop     rbx
        ret

# select_row: move the selection to row rax (clamped) and remember which
# socket it is, so that it stays selected when the list is sorted again.
select_row:
        mov     rcx, [rip + nitems]
        dec     rcx
        cmp     rax, rcx
        jle     2f
        mov     rax, rcx
2:      test    rax, rax
        jns     3f
        xor     eax, eax
3:      mov     [rip + sel], rax
        lea     rax, [rax + rax*2]
        lea     rdx, [rip + items]
        mov     rax, [rdx + rax*8 + 8]
        test    rcx, rcx
        jns     4f
        xor     eax, eax                # the list is empty
4:      mov     [rip + sel_cookie], rax
        ret

# ---------------------------------------------------------- terminal, files

set_signal:                             # edi = signal, rsi = action (kept)
        xor     edx, edx
        mov     r10d, 8
        sys     SYS_rt_sigaction
        ret

raw_mode:
        lea     rsi, [rip + termios_old]
        lea     rdi, [rip + termios_raw]
        mov     ecx, 64
        rep movsb
        lea     rdx, [rip + termios_raw]
        and     dword ptr [rdx], ~0x500         # IXON, ICRNL
        and     dword ptr [rdx + 12], ~0x800b   # ISIG, ICANON, ECHO, IEXTEN
        mov     byte ptr [rdx + 22], 0          # VTIME
        mov     byte ptr [rdx + 23], 1          # VMIN
        mov     dword ptr [rip + raw_active], 1
        xor     edi, edi
        mov     esi, TCSETSW
        sys     SYS_ioctl
        ret

leave_screen:
        cmp     dword ptr [rip + raw_active], 0
        je      2f
        mov     edi, 1
        lea     rsi, [rip + scr_leave]
        mov     edx, offset scr_leave_len
        sys     SYS_write
        xor     edi, edi
        mov     esi, TCSETSW
        lea     rdx, [rip + termios_old]
        sys     SYS_ioctl
2:      ret

# get_winsize: update rows and cols. rax < 0 when stdout is not a terminal.
get_winsize:
        mov     edi, 1
        mov     esi, TIOCGWINSZ
        lea     rdx, [rip + winsz]
        sys     SYS_ioctl
        test    rax, rax
        js      2f
        movzx   ecx, word ptr [rip + winsz]
        mov     edx, MAX_ROWS
        cmp     ecx, edx
        cmova   ecx, edx
        mov     [rip + rows], ecx
        movzx   ecx, word ptr [rip + winsz + 2]
        mov     edx, MAX_COLS
        cmp     ecx, edx
        cmova   ecx, edx
        mov     [rip + cols], ecx
2:      ret

now_us:                                 # rax = monotonic time in microseconds
        mov     edi, 1                  # CLOCK_MONOTONIC
        lea     rsi, [rip + ts]
        sys     SYS_clock_gettime
        mov     rax, [rip + ts + 8]
        xor     edx, edx
        mov     ecx, 1000
        div     rcx
        imul    rcx, [rip + ts], 1000000
        add     rax, rcx
        ret

now_ms:
        call    now_us
        xor     edx, edx
        mov     ecx, 1000
        div     rcx
        ret

# read_file: read path rdi into the FILEBUF_SIZE buffer at rsi, terminated
# by a 0 byte. A file that cannot be read gives an empty buffer.
read_file:
        push    rsi
        xor     esi, esi
        sys     SYS_open
        pop     rsi
# read_fd: as above, but consume and close the descriptor in rax.
read_fd:
        push    rbx
        push    r12
        push    r13
        mov     r12, rsi
        xor     r13d, r13d
        test    rax, rax
        js      .Lrf_end
        mov     ebx, eax
.Lrf_more:
        mov     edi, ebx
        lea     rsi, [r12 + r13]
        mov     edx, FILEBUF_SIZE - 1
        sub     rdx, r13
        jz      .Lrf_close
        sys     SYS_read
        test    rax, rax
        jle     .Lrf_close
        add     r13, rax
        jmp     .Lrf_more
.Lrf_close:
        mov     edi, ebx
        sys     SYS_close
.Lrf_end:
        mov     byte ptr [r12 + r13], 0
        mov     rax, r13
        pop     r13
        pop     r12
        pop     rbx
        ret

# proc_path: pathbuf = "/proc/" + eax + the string at rsi. Returns rdi=pathbuf.
proc_path:
        push    rsi
        call    fmt_dec
        push    rsi                     # digits
        lea     rdi, [rip + pathbuf]
        lea     rsi, [rip + p_proc]
        call    copy_str
        mov     al, '/'
        stosb
        pop     rsi
        call    copy_str
        pop     rsi
        call    copy_str
        mov     byte ptr [rdi], 0
        lea     rdi, [rip + pathbuf]
        ret

copy_str:                               # append rsi to rdi, without the 0
        lodsb
        test    al, al
        jz      2f
        stosb
        jmp     copy_str
2:      ret

# parse_dec: skip spaces and read a decimal number at rsi into rax.
parse_dec:
        xor     eax, eax
2:      cmp     byte ptr [rsi], ' '
        jne     3f
        inc     rsi
        jmp     2b
3:      movzx   edx, byte ptr [rsi]
        sub     edx, '0'
        cmp     edx, 9
        ja      4f
        lea     rax, [rax + rax*4]
        lea     rax, [rdx + rax*2]
        inc     rsi
        jmp     3b
4:      ret

next_line:                              # rsi = start of the next line
        lodsb
        cmp     al, 10
        je      2f
        test    al, al
        jnz     next_line
        dec     rsi                     # stay on the terminating 0
2:      ret

# ----------------------------------------------------------------- sampling

# sample: take a new snapshot and derive rates by comparing it with the
# previous one.
sample:
        push    rbx
        push    rbp
        push    r12
        call    now_ms
        mov     rdx, rax
        sub     rdx, [rip + last_ms]
        mov     [rip + last_ms], rax
        cmp     rdx, 1
        adc     rdx, 0                  # never divide by zero
        mov     [rip + dt_ms], rdx

        mov     rax, [rip + recs_cur]
        xchg    rax, [rip + recs_prev]
        mov     [rip + recs_cur], rax
        mov     rax, [rip + ncur]
        mov     [rip + nprev], rax
        mov     qword ptr [rip + ncur], 0
        mov     dword ptr [rip + diag_failed], 0

        xor     eax, eax
        lea     rdi, [rip + cookie_hash]
        mov     ecx, COOKIE_SLOTS / 2
        rep stosq
        lea     rdi, [rip + listen_map]
        mov     ecx, 131072
        rep stosq
        lea     rdi, [rip + port_counts]
        stosq
        stosq
        lea     rdi, [rip + conn_counts]
        stosq
        stosq

        # Index the previous snapshot by cookie.
        mov     rbx, [rip + recs_prev]
        xor     ebp, ebp
.Lsm_index:
        cmp     rbp, [rip + nprev]
        jae     .Lsm_dump
        mov     rax, [rbx]
        call    cookie_slot
        inc     ebp
        mov     [rdx], ebp
        add     rbx, R_SIZE
        jmp     .Lsm_index

.Lsm_dump:
        mov     byte ptr [rip + nl_proto], PROTO_TCP
        lea     rsi, [rip + nl_req_tcp]
        mov     edx, 76
        call    diag_request
        cmp     dword ptr [rip + diag_failed], 0
        je      2f
        mov     dword ptr [rip + diag_failed], 0
        mov     qword ptr [rip + ncur], 0
        mov     edi, AF_INET            # not supported: one family at a time
        mov     esi, PROTO_TCP
        call    diag_dump
        mov     edi, AF_INET6
        mov     esi, PROTO_TCP
        call    diag_dump
2:
        mov     edi, AF_INET
        mov     esi, PROTO_UDP
        call    diag_dump
        mov     edi, AF_INET6
        mov     esi, PROTO_UDP
        call    diag_dump
        call    sample_ifaces
        call    sample_system
        call    resolve_owners
        cmp     dword ptr [rip + view], V_PROCESSES
        jne     2f
        call    sample_procs
2:

        # First pass: find the ports that accept traffic.
        mov     rbx, [rip + recs_cur]
        mov     rbp, [rip + ncur]
.Lsm_listen:
        test    rbp, rbp
        jz      .Lsm_listen_done
        mov     al, [rbx + R_STATE]
        cmp     byte ptr [rbx + R_PROTO], PROTO_UDP
        je      .Lsm_udp
        cmp     al, ST_LISTEN
        jne     .Lsm_listen_next
        jmp     .Lsm_is_listen
.Lsm_udp:
        cmp     al, ST_CLOSE            # a UDP socket without a fixed peer
        jne     .Lsm_listen_next
.Lsm_is_listen:
        or      byte ptr [rbx + R_FLAGS], F_LISTEN
        call    port_index
        lea     rdx, [rip + listen_map]
        mov     rcx, [rdx + rax*8]
        mov     [rbx + R_NEXT_LISTENER], rcx
        mov     [rdx + rax*8], rbx
.Lsm_listen_next:
        add     rbx, R_SIZE
        dec     rbp
        jmp     .Lsm_listen
.Lsm_listen_done:

        # Second pass: scope, direction, rates and owner of each socket.
        mov     rbx, [rip + recs_cur]
        mov     rbp, [rip + ncur]
.Lsm_rec:
        test    rbp, rbp
        jz      .Lsm_recs_done
        call    port_index
        test    byte ptr [rbx + R_FLAGS], F_LISTEN
        jnz     .Lsm_listener
        lea     rdx, [rip + listen_map]
        mov     rdx, [rdx + rax*8]
.Lsm_candidate:
        test    rdx, rdx
        jz      .Lsm_peer
        mov     al, [rdx + R_NATIVE_FAMILY]
        cmp     al, [rbx + R_NATIVE_FAMILY]
        jne     .Lsm_next_listener
        mov     eax, [rdx + R_IFINDEX]
        test    eax, eax
        jz      2f
        cmp     eax, [rbx + R_IFINDEX]
        jne     .Lsm_next_listener
2:      mov     rax, [rdx + R_SADDR]
        mov     rcx, [rdx + R_SADDR + 8]
        mov     r8, rax
        or      r8, rcx
        jz      .Lsm_match_listener     # wildcard
        cmp     rax, [rbx + R_SADDR]
        jne     .Lsm_next_listener
        cmp     rcx, [rbx + R_SADDR + 8]
        jne     .Lsm_next_listener
.Lsm_match_listener:
        inc     dword ptr [rdx + R_CONNECTIONS]
        or      byte ptr [rbx + R_FLAGS], F_INBOUND
.Lsm_next_listener:
        mov     rdx, [rdx + R_NEXT_LISTENER]
        jmp     .Lsm_candidate
.Lsm_peer:
        lea     rsi, [rbx + R_DADDR]
        call    addr_scope
        # A connection to one of this computer's own addresses is local.
        mov     rcx, [rbx + R_SADDR]
        cmp     rcx, [rbx + R_DADDR]
        jne     .Lsm_conn_scope
        mov     rcx, [rbx + R_SADDR + 8]
        cmp     rcx, [rbx + R_DADDR + 8]
        jne     .Lsm_conn_scope
        xor     eax, eax
.Lsm_conn_scope:
        lea     rdx, [rip + conn_counts]
        jmp     .Lsm_scope
.Lsm_listener:
        lea     rsi, [rbx + R_SADDR]
        call    addr_scope
        lea     rdx, [rip + port_counts]
.Lsm_scope:
        mov     [rbx + R_SCOPE], al
        inc     dword ptr [rdx + rax*4]

        xor     r12d, r12d              # the previous record of this socket
        mov     rax, [rip + tick]
        mov     [rbx + R_SEEN], eax
        test    rax, rax
        jz      .Lsm_owner              # first snapshot: nothing to compare
        mov     rax, [rbx]
        call    cookie_slot
        mov     eax, [rdx]
        test    eax, eax
        jz      .Lsm_owner              # no baseline: lifetime bytes are not a rate
        dec     eax
        shl     rax, 8                  # R_SIZE
        add     rax, [rip + recs_prev]
        mov     r12, rax
        mov     ecx, [rax + R_SEEN]
        mov     [rbx + R_SEEN], ecx
        # Keep the direction: the listening port can close before the
        # connections that came in through it.
        mov     cl, [rax + R_FLAGS]
        test    cl, F_LISTEN
        jnz     .Lsm_owner
        and     cl, F_INBOUND
        and     byte ptr [rbx + R_FLAGS], ~F_INBOUND
        or      [rbx + R_FLAGS], cl
        test    byte ptr [r12 + R_FLAGS], F_TCP_INFO
        jz      .Lsm_owner
        test    byte ptr [rbx + R_FLAGS], F_TCP_INFO
        jz      .Lsm_owner
        mov     rax, [rbx + R_RX]
        mov     rcx, [r12 + R_RX]
        call    rate
        mov     [rbx + R_RXRATE], rax
        mov     rax, [rbx + R_TX]
        mov     rcx, [r12 + R_TX]
        call    rate
        mov     [rbx + R_TXRATE], rax
        add     rax, [rbx + R_RXRATE]
        call    rate_level
        mov     edx, eax
        xor     eax, eax
        test    r12, r12
        jz      2f
        mov     rax, [r12 + R_HIST]
2:      shl     rax, 4
        or      rax, rdx
        mov     [rbx + R_HIST], rax

.Lsm_owner:
        mov     eax, [rbx + R_INODE]
        test    eax, eax
        jz      .Lsm_rec_next
        call    inode_slot
        mov     eax, [rdx + 4]
        test    eax, eax
        jz      .Lsm_rec_next
        mov     [rbx + R_PID], eax
        test    r12, r12
        jz      3f
        cmp     dword ptr [rip + scanned], 0
        jne     3f
        cmp     [r12 + R_PID], eax
        jne     3f
        movups  xmm0, [r12 + R_COMM]    # unchanged since the last snapshot
        movups  [rbx + R_COMM], xmm0
        jmp     .Lsm_rec_next
3:      call    read_comm
.Lsm_rec_next:
        add     rbx, R_SIZE
        dec     rbp
        jmp     .Lsm_rec

.Lsm_recs_done:
        cmp     qword ptr [rip + tick], 0
        je      .Lsm_end
        mov     rax, [rip + hist_len]
        inc     qword ptr [rip + hist_len]
        and     eax, HIST - 1
        mov     rcx, [rip + rate_rx]
        lea     rdx, [rip + hist_rx]
        mov     [rdx + rax*8], rcx
        mov     rcx, [rip + rate_tx]
        lea     rdx, [rip + hist_tx]
        mov     [rdx + rax*8], rcx
        mov     ecx, [rip + cpu_load]
        lea     rdx, [rip + hist_cpu]
        mov     [rdx + rax*8], rcx
        mov     rbx, rax
        call    mem_permille
        lea     rdx, [rip + hist_mem]
        mov     [rdx + rbx*8], rax
.Lsm_end:
        inc     qword ptr [rip + tick]
        pop     r12
        pop     rbp
        pop     rbx
        ret

# rate: rax = bytes per second between counter rcx (before) and rax (now).
rate:
        sub     rax, rcx
        jae     2f
        xor     eax, eax                # the counter was reset
2:      imul    rax, rax, 1000
        xor     edx, edx
        div     qword ptr [rip + dt_ms]
        ret

# rate_level: eax = 0 for no traffic, else 1-8. Every level stands for eight
# times more than the one before; 8 starts at 16 MB/s.
rate_level:
        test    rax, rax
        jz      3f
        bsr     rax, rax
        xor     edx, edx
        mov     ecx, 3
        div     ecx
        cmp     eax, 1
        adc     eax, 0
        cmp     eax, 8
        jbe     3f
        mov     eax, 8
3:      ret

port_index:                             # rax = table index of rbx's local port
        movzx   eax, word ptr [rbx + R_SPORT]
        cmp     byte ptr [rbx + R_PROTO], PROTO_UDP
        jne     2f
        add     eax, 65536
2:      ret

# cookie_slot: find cookie rax in cookie_hash. Returns rdx = its slot, or
# the empty slot where it belongs. The table is at most half full.
cookie_slot:
        mov     r10, 0x9e3779b97f4a7c15
        imul    r10, rax
        shr     r10, 49                 # 15 bits = COOKIE_SLOTS
        lea     r11, [rip + cookie_hash]
2:      lea     rdx, [r11 + r10*4]
        mov     ecx, [rdx]
        test    ecx, ecx
        jz      3f
        dec     ecx
        shl     rcx, 8
        add     rcx, [rip + recs_prev]
        cmp     [rcx], rax
        je      3f
        inc     r10d
        and     r10d, COOKIE_SLOTS - 1
        jmp     2b
3:      ret

inode_slot:                             # the same for inode eax
        imul    r10d, eax, 0x9e3779b1
        shr     r10d, 16
        lea     r11, [rip + inode_hash]
2:      lea     rdx, [r11 + r10*8]
        cmp     dword ptr [rdx], 0
        je      3f
        cmp     [rdx], eax
        je      3f
        inc     r10d
        and     r10d, INODE_SLOTS - 1
        jmp     2b
3:      ret

# addr_scope: classify the address at rsi for the record at rbx. Returns eax.
addr_scope:
        cmp     byte ptr [rbx + R_FAMILY], AF_INET6
        je      .Las_v6
        mov     eax, [rsi]
        bswap   eax
        test    eax, eax
        jz      .Las_any
        mov     ecx, eax
        shr     ecx, 24
        cmp     ecx, 127
        je      .Las_loop
        cmp     ecx, 10
        je      .Las_private
        cmp     ecx, 224                # multicast and reserved
        jae     .Las_private
        mov     ecx, eax
        shr     ecx, 20
        cmp     ecx, 0xac1              # 172.16/12
        je      .Las_private
        shr     eax, 16
        cmp     eax, 0xc0a8             # 192.168/16
        je      .Las_private
        cmp     eax, 0xa9fe             # 169.254/16
        je      .Las_private
        and     eax, 0xffc0
        cmp     eax, 0x6440             # 100.64/10, carrier NAT and VPNs
        je      .Las_private
        jmp     .Las_public
.Las_v6:
        mov     rax, [rsi]
        mov     rcx, [rsi + 8]
        bswap   rcx
        test    rax, rax
        jnz     .Las_v6_prefix
        test    rcx, rcx
        jz      .Las_any
        cmp     rcx, 1
        je      .Las_loop
.Las_v6_prefix:
        bswap   rax
        shr     rax, 54
        cmp     eax, 0x3fa              # fe80::/10
        je      .Las_private
        shr     eax, 2
        cmp     eax, 0xff               # multicast
        je      .Las_private
        shr     eax, 1
        cmp     eax, 0x7e               # fc00::/7
        je      .Las_private
.Las_public:
        mov     eax, SC_PUBLIC
        ret
.Las_private:
        mov     eax, SC_PRIVATE
        ret
.Las_any:
        mov     eax, SC_ANY
        ret
.Las_loop:
        xor     eax, eax
        ret

# diag_dump: add all sockets of family edi and protocol esi to recs_cur.
diag_dump:
        mov     [rip + nl_family], dil
        mov     [rip + nl_proto], sil
        lea     rsi, [rip + nl_req]
        mov     edx, 72

# diag_request: send the request at rsi, edx bytes long, and add the sockets
# in the answer. They get the protocol in nl_proto.
diag_request:
        push    rbx
        push    rbp
        push    r12
        mov     edi, [rip + nl_fd]
        sys     SYS_write
        cmp     rax, rdx
        jne     .Ldd_failed
.Ldd_read:
        mov     edi, [rip + nl_fd]
        lea     rsi, [rip + nlbuf]
        mov     edx, NLBUF_SIZE
        sys     SYS_read
        cmp     rax, -EINTR
        je      .Ldd_read
        test    rax, rax
        jle     .Ldd_failed
        lea     rbx, [rip + nlbuf]      # current message
        lea     rbp, [rbx + rax]        # end of the data
.Ldd_msg:
        mov     rax, rbp
        sub     rax, rbx
        cmp     rax, 16
        jl      .Ldd_read
        mov     r12d, [rbx]
        cmp     r12, 16
        jb      .Ldd_failed
        cmp     r12, rax
        ja      .Ldd_failed
        movzx   eax, word ptr [rbx + 4]
        cmp     eax, 3                  # NLMSG_DONE, may carry an error code
        je      .Ldd_done
        cmp     eax, 2                  # NLMSG_ERROR
        je      .Ldd_failed
        cmp     eax, 20
        je      2f
        cmp     eax, 18
        jne     .Ldd_next
2:
        cmp     r12, 16 + 72
        jb      .Ldd_next
        call    add_socket
.Ldd_next:
        add     r12, 3
        and     r12, -4
        add     rbx, r12
        jmp     .Ldd_msg
.Ldd_done:
        cmp     r12, 20
        jb      .Ldd_return
        cmp     dword ptr [rbx + 16], 0
        jge     .Ldd_return
.Ldd_failed:
        mov     dword ptr [rip + diag_failed], 1
.Ldd_return:
        pop     r12
        pop     rbp
        pop     rbx
        ret

# add_socket: turn the inet_diag_msg in the message at rbx (length r12) into
# a record. Sockets beyond MAX_SOCKS are left out.
add_socket:
        mov     r8, [rip + ncur]
        cmp     r8, MAX_SOCKS
        jae     .Lad_return
        inc     qword ptr [rip + ncur]
        shl     r8, 8
        add     r8, [rip + recs_cur]
        mov     rdi, r8
        xor     eax, eax
        mov     ecx, R_SIZE / 8
        rep stosq
        lea     rsi, [rbx + 16]

        mov     rax, [rsi + 44]
        mov     [r8 + R_COOKIE], rax
        mov     eax, [rsi + 40]
        mov     [r8 + R_IFINDEX], eax
        mov     al, [rsi]
        mov     [r8 + R_FAMILY], al
        mov     [r8 + R_NATIVE_FAMILY], al
        mov     al, [rsi + 1]
        mov     [r8 + R_STATE], al
        mov     al, [rip + nl_proto]
        mov     [r8 + R_PROTO], al
        mov     ax, [rsi + 4]
        xchg    al, ah
        mov     [r8 + R_SPORT], ax
        mov     ax, [rsi + 6]
        xchg    al, ah
        mov     [r8 + R_DPORT], ax
        mov     eax, [rsi + 56]
        mov     [r8 + R_RQ], eax
        mov     eax, [rsi + 60]
        mov     [r8 + R_WQ], eax
        mov     eax, [rsi + 64]
        mov     [r8 + R_UID], eax
        mov     eax, [rsi + 68]
        mov     [r8 + R_INODE], eax

        cmp     byte ptr [rsi], AF_INET6
        jne     .Lad_v4
        cmp     qword ptr [rsi + 8], 0
        jne     .Lad_v6
        cmp     dword ptr [rsi + 16], 0xffff0000
        jne     .Lad_v6
        # IPv4 traffic on an IPv6 socket (::ffff:a.b.c.d): show it as IPv4.
        mov     byte ptr [r8 + R_FAMILY], AF_INET
        mov     eax, [rsi + 20]
        mov     [r8 + R_SADDR], eax
        mov     eax, [rsi + 36]
        mov     [r8 + R_DADDR], eax
        jmp     .Lad_attrs
.Lad_v4:
        mov     eax, [rsi + 8]
        mov     [r8 + R_SADDR], eax
        mov     eax, [rsi + 24]
        mov     [r8 + R_DADDR], eax
        jmp     .Lad_attrs
.Lad_v6:
        movups  xmm0, [rsi + 8]
        movups  [r8 + R_SADDR], xmm0
        movups  xmm0, [rsi + 24]
        movups  [r8 + R_DADDR], xmm0

.Lad_attrs:
        cmp     byte ptr [r8 + R_PROTO], PROTO_TCP
        jne     .Lad_return
        cmp     byte ptr [r8 + R_STATE], ST_LISTEN
        je      .Lad_return
        lea     rdi, [rbx + r12]        # end of the message
        add     rsi, 72
.Lad_attr:
        lea     rax, [rsi + 4]
        cmp     rax, rdi
        ja      .Lad_return
        movzx   ecx, word ptr [rsi]
        cmp     ecx, 4
        jb      .Lad_return
        lea     rax, [rsi + rcx]
        cmp     rax, rdi
        ja      .Lad_return
        cmp     word ptr [rsi + 2], 2   # INET_DIAG_INFO: struct tcp_info
        jne     .Lad_attr_next
        cmp     ecx, 4 + 136
        jb      .Lad_attr_next
        or      byte ptr [r8 + R_FLAGS], F_TCP_INFO
        mov     eax, [rsi + 4 + 68]     # tcpi_rtt
        mov     [r8 + R_RTT], eax
        mov     rax, [rsi + 4 + 120]    # tcpi_bytes_acked, counts the handshake
        cmp     ecx, 4 + 216
        jb      2f                      # Linux before 4.19
        mov     rax, [rsi + 4 + 200]    # tcpi_bytes_sent
        sub     rax, [rsi + 4 + 208]    # tcpi_bytes_retrans
2:      mov     [r8 + R_TX], rax
        # After the other side has closed (CLOSE-WAIT, LAST-ACK, CLOSING),
        # the kernel has counted its close as one received byte.
        mov     rax, [rsi + 4 + 128]    # tcpi_bytes_received
        movzx   edx, byte ptr [r8 + R_STATE]
        mov     r9d, 0xb00
        bt      r9d, edx
        sbb     rax, 0
        mov     [r8 + R_RX], rax
.Lad_attr_next:
        add     ecx, 3
        and     ecx, -4
        add     rsi, rcx
        jmp     .Lad_attr
.Lad_return:
        ret

# sample_ifaces: read counters of all interfaces and mark those that hold a
# default route. rate_rx and rate_tx are the sums over the marked ones.
sample_ifaces:
        push    rbx
        push    rbp
        push    r12
        lea     rsi, [rip + ifs_cur]
        lea     rdi, [rip + ifs_prev]
        mov     ecx, MAX_IFS * I_SIZE / 8
        rep movsq
        mov     rax, [rip + nif]
        mov     [rip + nifprev], rax
        lea     rdi, [rip + ifs_cur]
        xor     eax, eax
        mov     [rip + nif], rax
        mov     ecx, MAX_IFS * I_SIZE / 8
        rep stosq

        lea     rdi, [rip + p_netdev]
        lea     rsi, [rip + filebuf]
        call    read_file
        lea     rsi, [rip + filebuf]
        call    next_line
        call    next_line
        lea     rbx, [rip + ifs_cur]
.Lsi_line:
        cmp     byte ptr [rsi], 0
        je      .Lsi_routes
        cmp     qword ptr [rip + nif], MAX_IFS
        jae     .Lsi_routes
2:      cmp     byte ptr [rsi], ' '
        jne     3f
        inc     rsi
        jmp     2b
3:      xor     ecx, ecx
.Lsi_name:
        lodsb
        test    al, al
        jz      .Lsi_routes
        cmp     al, ':'
        je      .Lsi_numbers
        cmp     ecx, 15
        jae     .Lsi_name
        mov     [rbx + rcx], al
        inc     ecx
        jmp     .Lsi_name
.Lsi_numbers:
        call    parse_dec
        mov     [rbx + I_RX], rax
        call    parse_dec               # packets
        call    parse_dec               # errors
        mov     r12, rax
        call    parse_dec               # dropped
        add     r12, rax
        call    parse_dec               # fifo, frame, compressed, multicast
        call    parse_dec
        call    parse_dec
        call    parse_dec
        call    parse_dec
        mov     [rbx + I_TX], rax
        call    parse_dec
        call    parse_dec
        add     r12, rax
        call    parse_dec
        add     r12, rax
        mov     [rbx + I_ERRS], r12
        call    next_line
        push    rsi
        lea     rdi, [rip + ifs_prev]
        mov     rcx, [rip + nifprev]
        call    find_iface
        test    rax, rax
        jz      .Lsi_no_prev
        mov     r8, rax
        mov     rax, [rbx + I_RX]
        mov     rcx, [r8 + I_RX]
        call    rate
        mov     [rbx + I_RXRATE], rax
        mov     rax, [rbx + I_TX]
        mov     rcx, [r8 + I_TX]
        call    rate
        mov     [rbx + I_TXRATE], rax
.Lsi_no_prev:
        pop     rsi
        inc     qword ptr [rip + nif]
        add     rbx, I_SIZE
        jmp     .Lsi_line

.Lsi_routes:
        # rbx is now a free scratch record (one past the last interface can
        # be out of the table, so use pathbuf for the name instead).
        lea     rbx, [rip + pathbuf]
        xor     ebp, ebp                # default routes found
        lea     rdi, [rip + p_route]
        lea     rsi, [rip + filebuf]
        call    read_file
        lea     rsi, [rip + filebuf]
        call    next_line
.Lsi_route:
        cmp     byte ptr [rsi], 0
        je      .Lsi_route_end
        mov     qword ptr [rbx], 0
        mov     qword ptr [rbx + 8], 0
        xor     ecx, ecx
.Lsi_route_name:
        lodsb
        test    al, al
        jz      .Lsi_route_end
        cmp     al, 9
        je      .Lsi_route_dest
        cmp     ecx, 15
        jae     .Lsi_route_name
        mov     [rbx + rcx], al
        inc     ecx
        jmp     .Lsi_route_name
.Lsi_route_dest:
        mov     rax, 0x3030303030303030 # destination 00000000
        cmp     [rsi], rax
        jne     .Lsi_route_next
        # A split VPN route such as 0.0.0.0/1 is not a default route.
        mov     ecx, 6                 # destination through metric
2:      cmp     byte ptr [rsi], 10
        jbe     3f
        inc     rsi
        jmp     2b
3:      cmp     byte ptr [rsi], 9
        jne     .Lsi_route_next
        inc     rsi
        dec     ecx
        jnz     2b
        cmp     [rsi], rax             # mask 00000000
        jne     .Lsi_route_next
        push    rsi
        lea     rdi, [rip + ifs_cur]
        mov     rcx, [rip + nif]
        call    find_iface
        pop     rsi
        test    rax, rax
        jz      .Lsi_route_next
        mov     dword ptr [rax + I_DEFAULT], 1
        inc     ebp
.Lsi_route_next:
        call    next_line
        jmp     .Lsi_route

.Lsi_route_end:
        # Without a default route, count everything except loopback.
        lea     rbx, [rip + ifs_cur]
        mov     rcx, [rip + nif]
        xor     eax, eax
        xor     edx, edx
.Lsi_sum:
        test    rcx, rcx
        jz      .Lsi_sum_done
        cmp     dword ptr [rbx + I_DEFAULT], 0
        jne     .Lsi_add
        test    ebp, ebp
        jnz     .Lsi_sum_next
        cmp     dword ptr [rbx], 0x6f6c # "lo"
        je      .Lsi_sum_next
.Lsi_add:
        add     rax, [rbx + I_RXRATE]
        add     rdx, [rbx + I_TXRATE]
.Lsi_sum_next:
        add     rbx, I_SIZE
        dec     rcx
        jmp     .Lsi_sum
.Lsi_sum_done:
        mov     [rip + rate_rx], rax
        mov     [rip + rate_tx], rdx
        pop     r12
        pop     rbp
        pop     rbx
        ret

# find_iface: find the 16-byte name at rbx in the table rdi with rcx entries.
find_iface:
        mov     rax, [rbx]
        mov     rdx, [rbx + 8]
2:      test    rcx, rcx
        jz      4f
        cmp     [rdi], rax
        jne     3f
        cmp     [rdi + 8], rdx
        je      5f
3:      add     rdi, I_SIZE
        dec     rcx
        jmp     2b
4:      xor     edi, edi
5:      mov     rax, rdi
        ret

# resolve_owners: make sure inode_hash has an entry for every socket in the
# snapshot. Walking /proc is by far the most expensive step, so it is done
# only when a socket appears that was not there at the last walk, when an
# owner has exited, and every RESCAN_TICKS refreshes.
resolve_owners:
        push    rbx
        push    rbp
        mov     dword ptr [rip + scanned], 0
        cmp     dword ptr [rip + force_scan], 0
        jne     .Lro_scan
        mov     rax, [rip + tick]
        xor     edx, edx
        mov     ecx, RESCAN_TICKS
        div     rcx
        test    edx, edx
        jz      .Lro_scan
        mov     rbx, [rip + recs_cur]
        mov     rbp, [rip + ncur]
2:      test    rbp, rbp
        jz      .Lro_return
        mov     eax, [rbx + R_INODE]
        test    eax, eax
        jz      3f
        call    inode_slot
        cmp     dword ptr [rdx], 0
        je      .Lro_scan
3:      add     rbx, R_SIZE
        dec     rbp
        jmp     2b
.Lro_scan:
        mov     dword ptr [rip + scanned], 1
        mov     dword ptr [rip + force_scan], 0
        mov     qword ptr [rip + ninodes], 0
        xor     eax, eax
        lea     rdi, [rip + inode_hash]
        mov     ecx, INODE_SLOTS
        rep stosq
        mov     rbx, [rip + recs_cur]
        mov     rbp, [rip + ncur]
4:      test    rbp, rbp
        jz      6f
        mov     eax, [rbx + R_INODE]
        test    eax, eax
        jz      5f
        call    inode_slot
        cmp     dword ptr [rdx], 0
        jne     5f
        mov     [rdx], eax
        inc     qword ptr [rip + ninodes]
5:      add     rbx, R_SIZE
        dec     rbp
        jmp     4b
6:      call    scan_procs
.Lro_return:
        pop     rbp
        pop     rbx
        ret

# ---------------------------------------------------- processes and system

# walk_proc: call the function at rdi with eax = pid for every process, in
# ascending order.
walk_proc:
        push    rbx
        push    rbp
        push    r12
        push    r14
        mov     r14, rdi
        lea     rdi, [rip + p_proc]
        mov     esi, O_DIRECTORY
        sys     SYS_open
        test    rax, rax
        js      .Lwp_return
        mov     r12d, eax
.Lwp_read:
        mov     edi, r12d
        lea     rsi, [rip + dents_proc]
        mov     edx, DENTS_SIZE
        sys     SYS_getdents64
        test    rax, rax
        jle     .Lwp_close
        lea     rbx, [rip + dents_proc]
        lea     rbp, [rbx + rax]
.Lwp_entry:
        cmp     rbx, rbp
        jae     .Lwp_read
        lea     rsi, [rbx + 19]         # d_name
        movzx   eax, word ptr [rbx + 16]
        add     rbx, rax
        movzx   eax, byte ptr [rsi]
        sub     eax, '1'
        cmp     eax, 8
        ja      .Lwp_entry
        call    parse_dec
        call    r14
        jmp     .Lwp_entry
.Lwp_close:
        mov     edi, r12d
        sys     SYS_close
.Lwp_return:
        pop     r14
        pop     r12
        pop     rbp
        pop     rbx
        ret

# scan_procs: fill in the pids of inode_hash from the "socket:[inode]" links
# in every /proc/PID/fd that may be read. When processes share a socket, the
# first one listed is kept.
scan_procs:
        lea     rdi, [rip + scan_pid]
        jmp     walk_proc

scan_pid:                               # eax = pid
        cmp     qword ptr [rip + ninodes], 0
        je      3f                      # every socket has an owner
        push    r13
        push    r14
        mov     r13d, eax
        lea     rsi, [rip + s_fd]
        call    proc_path
        mov     esi, O_DIRECTORY
        sys     SYS_open
        test    rax, rax
        js      2f                      # not ours, or already gone
        mov     r14d, eax
        call    scan_fds
        mov     edi, r14d
        sys     SYS_close
2:      pop     r14
        pop     r13
3:      ret

# sample_procs: take a new process snapshot only while the view is open and
# live. Keep the last snapshot when fewer than MIN_PROC_MS have passed.
sample_procs:
        cmp     dword ptr [rip + paused], 0
        jne     2f
        call    now_ms
        mov     rdx, rax
        sub     rdx, [rip + proc_ms]
        cmp     rdx, MIN_PROC_MS
        jb      2f
        mov     [rip + proc_ms], rax
        mov     [rip + proc_dt], rdx
        mov     rax, [rip + proc_cur]
        mov     [rip + merge_next], rax
        xchg    rax, [rip + proc_prev]
        mov     [rip + proc_cur], rax
        mov     [rip + proc_end], rax
        mov     rax, [rip + nproc]
        imul    rax, rax, P_SIZE
        add     rax, [rip + merge_next]
        mov     [rip + merge_end], rax
        mov     qword ptr [rip + nproc], 0
        lea     rdi, [rip + read_proc]
        call    walk_proc
        inc     dword ptr [rip + proc_tick]
2:      ret

# read_proc: add process eax to the snapshot. Skipped when it has ended.
read_proc:
        push    rbx
        push    rbp
        push    r12
        push    r13
        cmp     qword ptr [rip + nproc], MAX_PROCS
        jae     .Lrp_return
        mov     ebp, eax
        # Pin the task directory: a reused PID must not supply a new UID.
        lea     rsi, [rip + s_empty]
        call    proc_path
        mov     esi, O_DIRECTORY
        sys     SYS_open
        test    rax, rax
        js      .Lrp_return
        mov     r12d, eax
        mov     edi, eax
        lea     rsi, [rip + s_stat]
        xor     edx, edx
        sys     SYS_openat
        test    rax, rax
        js      .Lrp_close
        mov     ebx, eax
        mov     edi, eax
        lea     rsi, [rip + linkbuf]
        mov     edx, 1023
        sys     SYS_read
        mov     r13, rax
        mov     edi, ebx
        sys     SYS_close
        test    r13, r13
        jle     .Lrp_close

        mov     rbx, [rip + proc_end]
        mov     rdi, rbx
        xor     eax, eax
        mov     ecx, P_SIZE / 8
        rep stosq
        mov     [rbx + P_PID], ebp
        mov     edi, r12d
        call    read_proc_uid
        mov     [rbx + P_UID], eax
        mov     edi, r12d
        sys     SYS_close

        # "pid (name) state ...": the name may itself contain brackets, so
        # it ends at the last one.
        lea     rsi, [rip + linkbuf]
        lea     rdx, [rsi + r13]
        mov     byte ptr [rdx], 0
2:      dec     rdx
        cmp     rdx, rsi
        jbe     .Lrp_return
        cmp     byte ptr [rdx], ')'
        jne     2b
3:      lodsb
        cmp     al, '('
        jne     3b
        mov     rcx, rdx
        sub     rcx, rsi
        mov     eax, 15
        cmp     rcx, rax
        cmova   rcx, rax
        lea     rdi, [rbx + P_COMM]
        rep movsb
        mov     al, [rdx + 2]
        mov     [rbx + P_STATE], al
        lea     rsi, [rdx + 3]
        call    parse_dec
        mov     [rbx + P_PPID], eax
        mov     ecx, 4                  # pgrp session tty tpgid
        call    skip_fields
        call    parse_dec               # flags
        shr     eax, 21                 # PF_KTHREAD
        and     eax, 1
        mov     [rbx + P_KTHREAD], al
        mov     ecx, 4                  # minflt cminflt majflt cmajflt
        call    skip_fields
        call    parse_dec               # utime
        mov     r12, rax
        call    parse_dec               # stime
        add     r12, rax
        mov     [rbx + P_TICKS], r12
        mov     ecx, 4                  # cutime cstime priority nice
        call    skip_fields
        call    parse_dec
        mov     [rbx + P_THREADS], eax
        mov     ecx, 1                  # itrealvalue
        call    skip_fields
        call    parse_dec
        mov     [rbx + P_START], rax
        mov     ecx, 1                  # vsize
        call    skip_fields
        call    parse_dec               # rss in pages
        shl     rax, 12
        mov     [rbx + P_RSS], rax
        shr     rax, 10
        imul    rax, rax, 1000
        xor     edx, edx
        mov     rcx, [rip + mem_total]
        test    rcx, rcx
        jz      4f
        div     rcx
        mov     [rbx + P_MEM], eax
4:
        # Both snapshots are in pid order, so the previous record is found
        # by walking them side by side.
        mov     r8, [rip + merge_next]
5:      cmp     r8, [rip + merge_end]
        jae     6f
        cmp     [r8 + P_PID], ebp
        jae     6f
        add     r8, P_SIZE
        jmp     5b
6:      mov     [rip + merge_next], r8
        mov     eax, [rip + proc_tick]
        mov     [rbx + P_SEEN], eax
        xor     r9d, r9d                # its earlier activity
        cmp     r8, [rip + merge_end]
        jae     7f
        cmp     [r8 + P_PID], ebp
        jne     7f
        mov     rcx, [rbx + P_START]    # the same pid can be a new process
        cmp     rcx, [r8 + P_START]
        jne     7f
        sub     r12, [r8 + P_TICKS]
        mov     r9, [r8 + P_HIST]
        mov     ecx, [r8 + P_SEEN]
        mov     [rbx + P_SEEN], ecx
7:      test    eax, eax
        jz      9f                      # first snapshot: no rate yet
        imul    rax, r12, 10000         # ticks are 10 ms; tenths of a percent
        xor     edx, edx
        div     qword ptr [rip + proc_dt]
        imul    ecx, [rip + ncpu], 1000
        cmp     rax, rcx
        cmova   rax, rcx
        mov     [rbx + P_CPU], eax
        test    eax, eax
        jz      8f
        shr     eax, 7                  # about 1000 / 8
        inc     eax
        mov     ecx, 8
        cmp     eax, ecx
        cmova   eax, ecx
8:      shl     r9, 4
        or      r9, rax
        mov     [rbx + P_HIST], r9
9:      inc     qword ptr [rip + nproc]
        add     qword ptr [rip + proc_end], P_SIZE
        jmp     .Lrp_return
.Lrp_close:
        mov     edi, r12d
        sys     SYS_close
.Lrp_return:
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

# read_proc_uid: effective uid from task directory edi, or UID_UNKNOWN. The ownership of
# /proc/PID/stat can differ from the uid of a non-dumpable process.
read_proc_uid:
        lea     rsi, [rip + s_status]
        xor     edx, edx
        sys     SYS_openat
        lea     rsi, [rip + filebuf]
        call    read_fd
        lea     rsi, [rip + filebuf]
2:      cmp     byte ptr [rsi], 0
        je      .Lrpu_unknown
        cmp     dword ptr [rsi], 0x3a646955     # "Uid:"
        je      3f
        call    next_line
        jmp     2b
3:      add     rsi, 4
        mov     ecx, 2                  # tab-separated real and effective uids
4:      cmp     byte ptr [rsi], 9
        jne     .Lrpu_unknown
        inc     rsi
        cmp     byte ptr [rsi], '0'
        jb      .Lrpu_unknown
        cmp     byte ptr [rsi], '9'
        ja      .Lrpu_unknown
        lea     rdi, [rsi + 10]         # at most ten decimal digits for a uid
        call    parse_dec
        cmp     rsi, rdi
        ja      .Lrpu_unknown
        mov     edx, UID_UNKNOWN
        cmp     rax, rdx
        jae     .Lrpu_unknown
        dec     ecx
        jnz     4b
        cmp     byte ptr [rsi], 9       # saved and filesystem uids follow
        jne     .Lrpu_unknown
        ret
.Lrpu_unknown:
        mov     eax, UID_UNKNOWN
        ret

skip_fields:                            # skip ecx space-separated fields at rsi
        cmp     byte ptr [rsi], ' '
        jne     2f
        inc     rsi
        jmp     skip_fields
2:      cmp     byte ptr [rsi], ' '
        jbe     3f
        inc     rsi
        jmp     2b
3:      dec     ecx
        jnz     skip_fields
        ret

# sample_system: processor load per core, memory, load average and uptime.
sample_system:
        push    rbx
        push    rbp
        lea     rdi, [rip + p_stat]
        lea     rsi, [rip + filebuf]
        call    read_file
        lea     rsi, [rip + filebuf]
        lea     rbx, [rip + cpu_times]
        xor     ebp, ebp                # line 0 is the sum of all cores
.Lsy_cpu:
        cmp     word ptr [rsi], 0x7063  # "cp"u
        jne     .Lsy_cpus_done
        cmp     ebp, MAX_CPUS
        ja      .Lsy_cpus_done
        mov     ecx, 1
        call    skip_fields
        xor     r8d, r8d                # total
        xor     r9d, r9d                # idle and waiting for disks
        xor     ecx, ecx
2:      call    parse_dec               # user nice system idle iowait irq
        add     r8, rax                 # softirq steal
        lea     edx, [rcx - 3]
        cmp     edx, 1
        ja      3f
        add     r9, rax
3:      inc     ecx
        cmp     ecx, 8
        jb      2b
        mov     rax, r8
        sub     rax, r9                 # busy
        mov     rcx, r8
        mov     r10, rax
        sub     rax, [rbx]
        jns     4f
        xor     eax, eax
4:      sub     rcx, [rbx + 8]
        mov     [rbx], r10
        mov     [rbx + 8], r8
        jle     5f                      # no time has passed: keep the value
        imul    rax, rax, 1000
        xor     edx, edx
        div     rcx
        mov     ecx, 1000
        cmp     rax, rcx
        cmova   rax, rcx
        lea     rdx, [rip + cpu_load]
        mov     [rdx + rbp*4], eax
5:      call    next_line
        add     rbx, 16
        inc     ebp
        jmp     .Lsy_cpu
.Lsy_cpus_done:
        sub     ebp, 1
        jns     6f
        xor     ebp, ebp
6:      mov     [rip + ncpu], ebp

        lea     rdi, [rip + p_meminfo]
        lea     rsi, [rip + filebuf]
        call    read_file
        lea     rdi, [rip + k_total]
        call    find_value
        mov     [rip + mem_total], rax
        lea     rdi, [rip + k_free]
        call    find_value
        mov     [rip + mem_free], rax
        mov     rbx, rax
        lea     rdi, [rip + k_available]
        call    find_value
        mov     rcx, [rip + mem_total]
        sub     rcx, rax
        mov     [rip + mem_used], rcx
        sub     rax, rbx                # can be freed when it is needed
        jns     7f
        add     [rip + mem_free], rax   # keep the sum equal to the total
        xor     eax, eax
7:      mov     [rip + mem_cache], rax
        lea     rdi, [rip + k_swap_total]
        call    find_value
        mov     [rip + swap_total], rax
        lea     rdi, [rip + k_swap_free]
        call    find_value
        neg     rax
        add     rax, [rip + swap_total]
        mov     [rip + swap_used], rax

        lea     rdi, [rip + p_loadavg]
        lea     rsi, [rip + filebuf]
        call    read_file
        lea     rsi, [rip + filebuf]
        mov     ecx, 3                  # keep the first three numbers
        call    skip_fields
        mov     byte ptr [rsi], 0
        lea     rsi, [rip + filebuf]
        lea     rdi, [rip + load_text]
        mov     ecx, 31
        rep movsb
        lea     rdi, [rip + p_uptime]
        lea     rsi, [rip + filebuf]
        call    read_file
        lea     rsi, [rip + filebuf]
        call    parse_dec
        mov     [rip + uptime], rax
        pop     rbp
        pop     rbx
        ret

find_value:                             # rax = number after line start rdi
        lea     rsi, [rip + filebuf]
2:      cmp     byte ptr [rsi], 0
        je      5f
        xor     ecx, ecx
3:      mov     al, [rdi + rcx]
        test    al, al
        jz      4f
        cmp     al, [rsi + rcx]
        jne     6f
        inc     ecx
        jmp     3b
4:      add     rsi, rcx
        jmp     parse_dec
5:      xor     eax, eax
        ret
6:      call    next_line
        jmp     2b

mem_permille:                           # rax = used memory, tenths of a percent
        imul    rax, [rip + mem_used], 1000
        xor     edx, edx
        mov     rcx, [rip + mem_total]
        test    rcx, rcx
        jz      2f
        div     rcx
        ret
2:      xor     eax, eax
        ret

scan_fds:                               # r14d = fd directory, r13d = pid
        push    rbx
        push    rbp
.Lsf_read:
        mov     edi, r14d
        lea     rsi, [rip + dents_fd]
        mov     edx, DENTS_SIZE
        sys     SYS_getdents64
        test    rax, rax
        jle     .Lsf_return
        lea     rbx, [rip + dents_fd]
        lea     rbp, [rbx + rax]
.Lsf_entry:
        cmp     rbx, rbp
        jae     .Lsf_read
        lea     rsi, [rbx + 19]
        movzx   eax, word ptr [rbx + 16]
        add     rbx, rax
        cmp     byte ptr [rsi], '.'
        je      .Lsf_entry
        mov     edi, r14d
        lea     rdx, [rip + linkbuf]
        mov     r10d, 63
        sys     SYS_readlinkat
        cmp     rax, 9
        jl      .Lsf_entry
        lea     rsi, [rip + linkbuf]
        mov     byte ptr [rsi + rax], 0
        mov     rcx, 0x5b3a74656b636f73 # "socket:["
        cmp     [rsi], rcx
        jne     .Lsf_entry
        add     rsi, 8
        call    parse_dec
        test    eax, eax
        jz      .Lsf_entry
        call    inode_slot
        cmp     dword ptr [rdx], 0
        je      .Lsf_entry              # not an internet socket
        cmp     dword ptr [rdx + 4], 0
        jne     .Lsf_entry              # already owned
        mov     [rdx + 4], r13d
        dec     qword ptr [rip + ninodes]
        jmp     .Lsf_entry
.Lsf_return:
        pop     rbp
        pop     rbx
        ret

read_comm:                              # name of process eax into record rbx
        push    r12
        lea     rsi, [rip + s_comm]
        call    proc_path
        xor     esi, esi
        sys     SYS_open
        test    rax, rax
        js      3f
        mov     r12d, eax
        mov     edi, eax
        lea     rsi, [rbx + R_COMM]
        mov     edx, 15
        sys     SYS_read
        mov     edi, r12d
        sys     SYS_close
        lea     rdi, [rbx + R_COMM]     # cut at the newline
        mov     al, 10
        mov     ecx, 15
        repne scasb
        jne     2f
        mov     byte ptr [rdi - 1], 0
2:      pop     r12
        ret
3:      mov     dword ptr [rip + force_scan], 1 # it exited: look again
        jmp     2b

# ------------------------------------------------------------ list building

# build_list: collect the rows of the current view in items, sort them and
# find the selected socket again.
build_list:
        push    rbx
        push    rbp
        xor     r9d, r9d                # rows so far
        lea     rdi, [rip + items]
        cmp     dword ptr [rip + view], V_INTERFACES
        je      .Lbl_ifaces
        ja      .Lbl_procs

        mov     rbx, [rip + recs_cur]
        mov     rbp, [rip + ncur]
.Lbl_rec:
        test    rbp, rbp
        jz      .Lbl_sort
        movzx   eax, byte ptr [rbx + R_FLAGS]
        and     eax, F_LISTEN
        cmp     eax, [rip + view]       # F_LISTEN = 1 = the ports view
        jne     .Lbl_next
        movzx   ecx, byte ptr [rbx + R_SCOPE]
        cmp     dword ptr [rip + hide_local], 0
        je      .Lbl_keep
        cmp     ecx, SC_LOOP
        je      .Lbl_next
.Lbl_keep:
        cmp     dword ptr [rip + filter_len], 0
        je      .Lbl_matched
        push    rdi
        push    r9
        call    match_filter
        pop     r9
        pop     rdi
        test    eax, eax
        jz      .Lbl_next
        movzx   ecx, byte ptr [rbx + R_SCOPE]
        movzx   eax, byte ptr [rbx + R_FLAGS]
        and     eax, F_LISTEN
.Lbl_matched:
        test    eax, eax
        jz      .Lbl_conn_key
        # Ports: all networks first, then one address, then local only.
        xor     eax, eax
        cmp     ecx, SC_ANY
        je      2f
        inc     eax
        cmp     ecx, SC_LOOP
        jne     2f
        inc     eax
2:      shl     eax, 16
        mov     ax, [rbx + R_SPORT]
        jmp     .Lbl_store
.Lbl_conn_key:
        mov     ecx, [rip + sort_mode]
        cmp     ecx, 1
        je      .Lbl_by_process
        ja      .Lbl_by_port
        mov     rax, [rbx + R_RXRATE]
        add     rax, [rbx + R_TXRATE]
        not     rax                     # the highest rate comes first
        shr     rax, 1                  # and closed connections last
        cmp     byte ptr [rbx + R_STATE], ST_TIME_WAIT
        jne     .Lbl_store
        mov     rax, -1
        jmp     .Lbl_store
.Lbl_by_process:
        mov     rax, [rbx + R_COMM]
        bswap   rax
        dec     rax                     # no name: becomes the largest key
        jmp     .Lbl_store
.Lbl_by_port:
        movzx   eax, word ptr [rbx + R_DPORT]
.Lbl_store:
        mov     [rdi], rax
        mov     rax, [rbx]
        mov     [rdi + 8], rax
        mov     [rdi + 16], rbx
        add     rdi, 24
        inc     r9
.Lbl_next:
        add     rbx, R_SIZE
        dec     rbp
        jmp     .Lbl_rec

.Lbl_procs:
        mov     rbx, [rip + proc_cur]
        mov     rbp, [rip + nproc]
.Lbl_proc:
        test    rbp, rbp
        jz      .Lbl_sort
        cmp     dword ptr [rip + filter_len], 0
        je      2f
        push    rdi
        push    r9
        call    match_filter
        pop     r9
        pop     rdi
        test    eax, eax
        jz      .Lbl_proc_next
2:      mov     rcx, [rbx + P_RSS]
        mov     eax, [rip + proc_sort]
        cmp     eax, 2
        je      .Lbl_by_pid
        ja      .Lbl_by_name
        test    eax, eax
        jnz     3f
        mov     eax, [rbx + P_CPU]      # idle processes by memory
        shr     rcx, 10
        shl     rax, 40
        or      rcx, rax
3:      not     rcx                     # the largest comes first
        mov     rax, rcx
        jmp     .Lbl_proc_store
.Lbl_by_pid:
        mov     eax, [rbx + P_PID]
        jmp     .Lbl_proc_store
.Lbl_by_name:
        mov     rax, [rbx + P_COMM]
        bswap   rax
.Lbl_proc_store:
        mov     [rdi], rax
        mov     eax, [rbx + P_PID]
        shl     rax, 32
        mov     ecx, [rbx + P_START]
        or      rax, rcx
        mov     [rdi + 8], rax
        mov     [rdi + 16], rbx
        add     rdi, 24
        inc     r9
.Lbl_proc_next:
        add     rbx, P_SIZE
        dec     rbp
        jmp     .Lbl_proc

.Lbl_ifaces:
        lea     rbx, [rip + ifs_cur]
        xor     ebp, ebp
2:      cmp     rbp, [rip + nif]
        jae     .Lbl_sort
        inc     rbp
        cmp     dword ptr [rip + filter_len], 0
        je      3f
        push    rdi
        push    r9
        call    match_filter
        pop     r9
        pop     rdi
        test    eax, eax
        jz      4f
3:
        inc     r9
        mov     [rdi], rbp
        mov     [rdi + 8], rbp
        mov     [rdi + 16], rbx
        add     rdi, 24
4:      add     rbx, I_SIZE
        jmp     2b

.Lbl_sort:
        mov     [rip + nitems], r9
        call    sort_items
        mov     rax, [rip + sel_cookie]
        test    rax, rax
        jz      .Lbl_first
        lea     rdx, [rip + items]
        xor     ecx, ecx
2:      cmp     rcx, [rip + nitems]
        jae     .Lbl_gone
        cmp     [rdx + 8], rax
        je      3f
        add     rdx, 24
        inc     rcx
        jmp     2b
3:      mov     [rip + sel], rcx
        jmp     .Lbl_return
.Lbl_gone:
        mov     rax, [rip + sel]        # closed: take what is there now
        call    select_row
        jmp     .Lbl_return
.Lbl_first:
        mov     [rip + sel], rax
.Lbl_return:
        pop     rbp
        pop     rbx
        ret

fold_case:                              # al = lower case of al
        cmp     al, 'A'
        jb      2f
        cmp     al, 'Z'
        ja      2f
        or      al, 0x20
2:      ret

# match_filter: eax = 1 when the filter occurs in the text of record rbx,
# ignoring case. Sockets: protocol, process, pid, addresses, ports, service.
# Processes: pid, user, name and command line.
match_filter:
        push    r13
        push    r14
        push    r15
        lea     r15, [rip + matchbuf]
        xor     r14d, r14d
        mov     r13d, 4000
        cmp     dword ptr [rip + view], V_INTERFACES
        jne     1f
        mov     rsi, rbx
        mov     ecx, 16
        call    puts_safe
        jmp     8f
1:
        cmp     dword ptr [rip + view], V_PROCESSES
        jne     2f
        mov     eax, [rbx + P_PID]
        call    put_dec
        say     " "
        mov     eax, [rbx + P_UID]
        call    put_user
        say     " "
        lea     rsi, [rbx + P_COMM]
        mov     ecx, 16
        call    puts_safe
        say     " "
        mov     eax, [rbx + P_PID]
        call    put_cmdline
        jmp     8f
2:      call    put_proto
        say     " "
        call    put_process
        say     " "
        mov     eax, [rbx + R_PID]
        call    put_dec
        say     " "
        call    put_local
        say     " "
        test    byte ptr [rbx + R_FLAGS], F_LISTEN
        jnz     2f
        call    put_remote
        say     " "
2:      call    put_service
8:      mov     byte ptr [r15], 0
        lea     rsi, [rip + matchbuf]
        lea     rdi, [rip + filter]
3:      xor     ecx, ecx                # try the filter at rsi
4:      mov     dl, [rdi + rcx]
        test    dl, dl
        jz      6f                      # all of it matched
        mov     al, [rsi + rcx]
        test    al, al
        jz      5f                      # end of the text
        call    fold_case
        inc     ecx
        cmp     al, dl
        je      4b
        inc     rsi
        jmp     3b
5:      xor     eax, eax
        jmp     7f
6:      mov     eax, 1
7:      pop     r15
        pop     r14
        pop     r13
        ret

# Shell sort by key, remaining name bytes for name sorts, then identity.
sort_items:
        push    rbx
        push    r12
        push    rbp
        xor     ebp, ebp
        cmp     dword ptr [rip + view], V_PROCESSES
        jne     2f
        cmp     dword ptr [rip + proc_sort], 3
        jne     3f
        mov     ebp, P_COMM + 8
        jmp     3f
2:      cmp     dword ptr [rip + view], V_CONNECTIONS
        jne     3f
        cmp     dword ptr [rip + sort_mode], 1
        jne     3f
        mov     ebp, R_COMM + 8
3:
        lea     rbx, [rip + items]
        mov     r12, [rip + nitems]
        mov     r8, r12                 # gap
.Lso_gap:
        shr     r8, 1
        jz      .Lso_done
        mov     r9, r8                  # element to insert
.Lso_insert:
        cmp     r9, r12
        jae     .Lso_gap
        lea     rcx, [r9 + r9*2]
        lea     rcx, [rbx + rcx*8]      # hole
        mov     rax, [rcx]
        mov     rdx, [rcx + 8]
        mov     rsi, [rcx + 16]
        mov     r10, r9
.Lso_shift:
        cmp     r10, r8
        jb      .Lso_place
        sub     r10, r8
        lea     rdi, [r10 + r10*2]
        lea     rdi, [rbx + rdi*8]
        cmp     [rdi], rax
        jb      .Lso_place
        ja      .Lso_move
        test    ebp, ebp
        jz      .Lso_identity
        mov     r11, [rdi + 16]
        mov     r11, [r11 + rbp]
        bswap   r11
        push    rax
        mov     rax, [rsi + rbp]
        bswap   rax
        cmp     r11, rax
        pop     rax
        jb      .Lso_place
        ja      .Lso_move
.Lso_identity:
        cmp     [rdi + 8], rdx
        jbe     .Lso_place
.Lso_move:
        movups  xmm0, [rdi]
        movups  [rcx], xmm0
        mov     r11, [rdi + 16]
        mov     [rcx + 16], r11
        mov     rcx, rdi
        jmp     .Lso_shift
.Lso_place:
        mov     [rcx], rax
        mov     [rcx + 8], rdx
        mov     [rcx + 16], rsi
        inc     r9
        jmp     .Lso_insert
.Lso_done:
        pop     rbp
        pop     r12
        pop     rbx
        ret

# ----------------------------------------------------------- text primitives

# puts_safe: print at most ecx bytes of text that another program controls,
# such as a process name. Anything but printable ASCII becomes "?", so it
# cannot send control sequences to the terminal.
puts_safe:
        test    ecx, ecx
        jz      3f
        dec     ecx
        lodsb
        test    al, al
        jz      3f
        cmp     al, 0x20
        jb      2f
        cmp     al, 0x7f
        jb      4f
2:      mov     al, '?'
4:      call    putc
        jmp     puts_safe
3:      ret

raw:                                    # append rsi without counting columns
        lodsb
        test    al, al
        jz      2f
        mov     [r15], al
        inc     r15
        jmp     raw
2:      ret

field_start:                            # finish the field, start one eax wide
        push    rax
        mov     r13d, [rip + edge]
        mov     ecx, [rip + fld_end]
        call    pad_to
        pop     rax
        add     eax, [rip + fld_end]
        mov     [rip + fld_end], eax
        dec     eax                     # one space between fields
        cmp     r13d, eax
        cmova   r13d, eax
        ret

begin_line:                             # move to screen row eax
        mov     word ptr [r15], 0x5b1b  # ESC [
        add     r15, 2
        call    fmt_dec
        call    raw
        mov     dword ptr [r15], 0x48313b       # ;1H
        add     r15, 3
        xor     r14d, r14d
        mov     r13d, [rip + cols]
        mov     [rip + edge], r13d
        mov     dword ptr [rip + fld_end], 0
        ret

end_line:                               # fill the rest of the screen row
        mov     r13d, [rip + cols]
        mov     ecx, r13d
        jmp     pad_to

open_row:                               # screen row eax inside a full-width panel
        call    begin_line
        ground  B_BASE
        style   C_BORDER
        say     "│"
enter_panel:                            # text goes between the two borders
        dec     dword ptr [rip + edge]
        mov     r13d, [rip + edge]
        mov     dword ptr [rip + fld_end], 1
        style   C_TEXT
        ret

close_row:
        mov     r13d, [rip + edge]
        mov     ecx, r13d
        call    pad_to
        mov     r13d, [rip + cols]
        ground  B_BASE
        style   C_BORDER
        say     "│"
        ret

hline_to:                               # horizontal line up to column ecx
        mov     r13d, [rip + cols]
2:      cmp     r14d, ecx
        jae     3f
        mov     eax, G_HLINE
        call    putg
        jmp     2b
3:      ret

# set_style: eax = foreground colour, plus BOLD. Nothing is written when the
# terminal already has this style.
set_style:
        mov     edx, [rip + cur_ground]
        mov     ecx, edx
        shl     ecx, 8
        or      ecx, eax
        cmp     ecx, [rip + last_style]
        je      4f
        mov     [rip + last_style], ecx
        mov     dword ptr [r15], 0x3b305b1b     # ESC [ 0 ;
        add     r15, 4
        test    eax, BOLD
        jz      2f
        mov     word ptr [r15], 0x3b31          # 1 ;
        add     r15, 2
2:      and     eax, 31
        shl     eax, 5
        shl     edx, 5
        mov     rcx, [rip + palette]
        lea     rsi, [rcx + rax]
        lea     rdx, [rcx + rdx + 32*32]
        call    raw
        mov     byte ptr [r15], ';'
        inc     r15
        mov     rsi, rdx
        call    raw
        mov     byte ptr [r15], 'm'
        inc     r15
4:      ret

fmt_bytes:                              # 999 B, 1.2 kB, 34 MB: at most 6 long
        lea     rdi, [rip + numbuf_end]
        cmp     rax, 1000
        jae     2f
        sub     rdi, 2
        mov     word ptr [rdi], 0x4220  # " B"
        call    digits
        mov     rsi, rdi
        ret
2:      imul    rax, rax, 10            # count in tenths
        xor     r8d, r8d
        mov     ecx, 1000
3:      cmp     rax, 10000
        jb      4f
        xor     edx, edx
        div     rcx
        inc     r8d
        jmp     3b
4:      sub     rdi, 3
        mov     byte ptr [rdi], ' '
        lea     rdx, [rip + unit_letters]
        mov     dl, [rdx + r8]
        mov     [rdi + 1], dl
        mov     byte ptr [rdi + 2], 'B'
        mov     r8, rax
        xor     edx, edx
        mov     ecx, 10
        div     rcx
        cmp     r8, 100
        jae     5f
        add     dl, '0'
        sub     rdi, 2
        mov     byte ptr [rdi], '.'
        mov     [rdi + 1], dl
5:      call    digits
        mov     rsi, rdi
        ret

put_bytes:
        call    fmt_bytes
        jmp     puts

put_rate_cell:                          # rax, right-aligned; "·" when idle
        test    rax, rax
        jz      2f
        push    rax
        call    rate_level
        lea     rdx, [rip + level_colors]
        movzx   eax, byte ptr [rdx + rax]
        call    set_style
        pop     rax
        call    fmt_bytes
        jmp     putr
2:      style   C_BORDER
        sayr    "-"
        ret

put_addr:                               # address rsi of the record at rbx
        cmp     byte ptr [rbx + R_FAMILY], AF_INET6
        jne     put_ipv4
        mov     al, '['
        call    putc
        call    put_ipv6
        mov     al, ']'
        jmp     putc

put_local:
        lea     rsi, [rbx + R_SADDR]
        call    put_addr
        movzx   eax, word ptr [rbx + R_SPORT]
        jmp     put_port
put_remote:
        lea     rsi, [rbx + R_DADDR]
        call    put_addr
        movzx   eax, word ptr [rbx + R_DPORT]
put_port:
        push    rax
        mov     al, ':'
        call    putc
        pop     rax
        jmp     put_dec

put_proto:
        cmp     byte ptr [rbx + R_PROTO], PROTO_UDP
        je      2f
        say     "tcp"
        jmp     3f
2:      say     "udp"
3:      cmp     byte ptr [rbx + R_FAMILY], AF_INET6
        jne     4f
        mov     al, '6'
        call    putc
4:      ret

put_process:
        cmp     dword ptr [rbx + R_PID], 0
        je      2f
        lea     rsi, [rbx + R_COMM]
        mov     ecx, 16
        jmp     puts_safe
2:      say     "-"
        ret

put_pid_cell:
        mov     eax, [rbx + R_PID]
        test    eax, eax
        jz      2f
        call    fmt_dec
        jmp     putr
2:      sayr    "-"
        ret

# put_user: name of user id eax from /etc/passwd, the number, or "-" if unknown.
put_user:
        cmp     eax, UID_UNKNOWN
        jne     2f
        mov     al, '-'
        jmp     putc
2:      push    rbx
        push    r12
        mov     r12d, eax
        lea     rsi, [rip + passwd]
.Lpu_line:
        mov     rbx, rsi
        cmp     byte ptr [rsi], 0
        je      .Lpu_number
        mov     ecx, 2                  # the uid follows the second colon
.Lpu_colon:
        lodsb
        test    al, al
        jz      .Lpu_number
        cmp     al, 10
        je      .Lpu_line
        cmp     al, ':'
        jne     .Lpu_colon
        dec     ecx
        jnz     .Lpu_colon
        call    parse_dec
        cmp     rax, r12
        jne     .Lpu_next
        cmp     byte ptr [rsi], ':'
        jne     .Lpu_next
        xor     ecx, ecx
2:      cmp     byte ptr [rbx + rcx], ':'
        je      3f
        inc     ecx
        jmp     2b
3:      mov     rsi, rbx
        call    puts_safe
        jmp     .Lpu_return
.Lpu_next:
        call    next_line
        jmp     .Lpu_line
.Lpu_number:
        mov     eax, r12d
        call    put_dec
.Lpu_return:
        pop     r12
        pop     rbx
        ret

# find_service: rax = entry in services for the record at rbx, or 0. The
# port of the serving side is used: local when listening or inbound.
find_service:
        movzx   ecx, word ptr [rbx + R_DPORT]
        test    byte ptr [rbx + R_FLAGS], F_LISTEN + F_INBOUND
        jz      2f
        movzx   ecx, word ptr [rbx + R_SPORT]
2:      lea     rax, [rip + services]
3:      movzx   edx, word ptr [rax]
        test    edx, edx
        jz      4f
        cmp     edx, ecx
        je      5f
        add     rax, 16
        jmp     3b
4:      xor     eax, eax
5:      ret

put_service:
        call    find_service
        test    rax, rax
        jz      2f
        lea     rsi, [rax + 3]
        jmp     puts
2:      say     "-"
        ret

# is_risky: ZF clear when a sensitive service is reachable from outside.
is_risky:
        test    byte ptr [rbx + R_FLAGS], F_LISTEN
        jz      2f
        cmp     byte ptr [rbx + R_SCOPE], SC_LOOP
        je      2f
        call    find_service
        test    rax, rax
        jz      2f
        cmp     byte ptr [rax + 2], 0
2:      ret

put_mark:                               # first column of socket rows
        field   2
        call    is_risky
        jz      2f
        style   C_RED + BOLD
        say     "!"
        ret
2:      mov     eax, [rbx + R_SEEN]
        mov     ecx, [rip + tick]

put_new:                                # "+" if first seen (eax) shortly before
        test    eax, eax                # now (ecx), but not at the start
        jz      3f
        sub     ecx, eax
        cmp     ecx, NEW_TICKS
        ja      3f
        style   C_GREEN + BOLD
        say     "+"
3:      ret

proto_cell:
        field   5
        mov     eax, C_BLUE
        mov     ecx, C_PURPLE
        cmp     byte ptr [rbx + R_PROTO], PROTO_UDP
        cmove   eax, ecx
        call    set_style
        jmp     put_proto

# process_cell: every process name keeps its own colour.
process_cell:                           # eax = width
        call    field_start
        mov     rax, [rbx + R_COMM]
        call    name_style
        jmp     put_process

name_style:                             # colour for the name starting with rax
        test    rax, rax
        jz      2f
        mov     rcx, 0x9e3779b97f4a7c15
        imul    rax, rcx
        shr     rax, 61
        lea     rdx, [rip + name_colors]
        movzx   eax, byte ptr [rdx + rax]
        or      eax, BOLD
        jmp     3f
2:      mov     eax, C_DIM
3:      jmp     set_style

# ------------------------------------------------------------------- render
#
#   1             title bar
#   2 ..          download and upload graphs, graph_rows high plus borders
#   two rows      open ports and connections in total
#   list_top - 2  top border with the tabs, then the column titles
#   list_top ..   list_rows entries
#   last 7 rows   details of the selected entry (6) and the keys

render:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        call    get_winsize
        mov     eax, [rip + rows]       # taller screens get taller graphs
        mov     ecx, 3
        cmp     eax, 32
        jb      2f
        mov     ecx, 5
        cmp     eax, 44
        jb      2f
        mov     ecx, 8
2:      mov     [rip + graph_rows], ecx
        lea     edx, [rcx + 8]
        mov     [rip + list_top], edx
        sub     eax, 14
        sub     eax, ecx
        mov     [rip + list_rows], eax

        lea     r15, [rip + outbuf]
        mov     dword ptr [rip + last_style], -1
        ground  B_BASE
        lea     rsi, [rip + sync_on]
        call    raw
        cmp     dword ptr [rip + rows], MIN_ROWS
        jb      .Lre_small
        cmp     dword ptr [rip + cols], MIN_COLS
        jae     .Lre_draw
.Lre_small:
        mov     dword ptr [rip + list_rows], 1
        lea     rsi, [rip + clear_all]
        call    raw
        line    1
        style   C_TEXT
        say     "n3tmon needs a window of 80x22 or more. q quits."
        jmp     .Lre_flush
.Lre_draw:
        call    draw_title
        call    draw_traffic
        call    draw_summary
        call    draw_tabs
        call    draw_list
        call    draw_details
        call    draw_keys
.Lre_flush:
        lea     rsi, [rip + sync_off]
        call    raw
        call    flush_frame
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

flush_frame:                            # write outbuf up to r15
        lea     rsi, [rip + outbuf]
2:      mov     rdx, r15
        sub     rdx, rsi
        jz      3f
        mov     edi, 1
        sys     SYS_write
        cmp     rax, -EINTR
        je      2b
        test    rax, rax
        jle     quit
        add     rsi, rax
        jmp     2b
3:      ret

draw_title:
        line    1
        ground  B_ACCENT
        style   C_DARK + BOLD
        say     " N3TMON "
        ground  B_BAR
        style   C_WHITE + BOLD
        say     "  "
        lea     rsi, [rip + uts + 65]   # utsname.nodename
        mov     ecx, 24
        call    puts_safe
        say     "  "
        cmp     dword ptr [rip + paused], 0
        jne     2f
        style   C_GREEN + BOLD
        say     "● LIVE"
        jmp     3f
2:      style   C_ORANGE + BOLD
        say     "● PAUSED"
3:      style   C_DIM
        say     "  every "
        mov     rax, [rip + interval_ms]
        xor     edx, edx
        mov     ecx, 1000
        div     rcx
        call    put_dec
        say     " s"
        cmp     qword ptr [rip + cost_us], 0
        je      4f
        say     "  refresh "
        mov     rax, [rip + cost_us]
        call    put_ms
4:      style   C_YELLOW
        cmp     dword ptr [rip + diag_failed], 0
        je      5f
        style   C_RED + BOLD
        say     "  Socket list incomplete: kernel error"
        jmp     .Ldt_title_end
5:      cmp     qword ptr [rip + ncur], MAX_SOCKS
        jb      6f
        say     "  Only 16384 sockets are shown"
        jmp     .Ldt_title_end
6:      cmp     dword ptr [rip + euid], 0
        je      .Ldt_title_end
        say     "  sudo: all processes"
.Ldt_title_end:
        call    end_line
        ground  B_BASE
        ret

put_ms:                                 # rax microseconds as "1.2 ms"
        xor     edx, edx
        mov     ecx, 1000
        div     rcx
        push    rdx
        call    put_dec
        mov     al, '.'
        call    putc
        pop     rax
        xor     edx, edx
        mov     ecx, 100
        div     ecx
        call    put_dec
        say     " ms"
        ret

# draw_traffic: two panels with graphs, download and upload, or processor
# and memory in the process view. ebp = width of the left one, rbx and r12 =
# the values of a full-height bar.
draw_traffic:
        push    rbx
        push    rbp
        push    r12
        mov     ebp, [rip + cols]
        shr     ebp, 1
        line    2
        style   C_BORDER
        say     "╭─"
        cmp     dword ptr [rip + view], V_PROCESSES
        je      2f
        style   C_GRAD_DOWN + 4 + BOLD
        say     " ↓ DOWNLOAD "
        style   C_WHITE + BOLD
        mov     rax, [rip + rate_rx]
        call    put_bytes
        say     "/s "
        jmp     3f
2:      style   C_GRAD_DOWN + 4 + BOLD
        say     " CPU "
        style   C_WHITE + BOLD
        mov     eax, [rip + cpu_load]
        call    put_pct
3:      style   C_BORDER
        lea     ecx, [rbp - 1]
        call    hline_to
        say     "╮╭─"
        cmp     dword ptr [rip + view], V_PROCESSES
        je      4f
        style   C_GRAD_UP + 5 + BOLD
        say     " ↑ UPLOAD "
        style   C_WHITE + BOLD
        mov     rax, [rip + rate_tx]
        call    put_bytes
        say     "/s "
        jmp     5f
4:      style   C_GRAD_UP + 5 + BOLD
        say     " MEMORY "
        style   C_WHITE + BOLD
        call    mem_permille
        call    put_pct
        style   C_DIM
        mov     rax, [rip + mem_used]
        call    put_kb
        say     " of "
        mov     rax, [rip + mem_total]
        call    put_kb
        say     " "
5:      style   C_BORDER
        mov     ecx, [rip + cols]
        dec     ecx
        call    hline_to
        say     "╮"

        mov     ebx, 1000               # 100 percent
        mov     r12d, ebx
        cmp     dword ptr [rip + view], V_PROCESSES
        je      6f
        lea     rsi, [rip + hist_rx]
        mov     edi, ebp
        call    hist_max
        mov     rbx, rax
        lea     rsi, [rip + hist_tx]
        mov     edi, [rip + cols]
        sub     edi, ebp
        call    hist_max
        mov     r12, rax
6:
        mov     eax, [rip + graph_rows]
        push    rax
7:      dec     dword ptr [rsp]         # graph row, 0 = the bottom one
        js      8f
        mov     eax, [rip + graph_rows]
        add     eax, 2
        sub     eax, [rsp]
        call    begin_line
        style   C_BORDER
        say     "│"
        mov     eax, [rsp]
        mov     edx, C_GRAD_DOWN
        call    gradient_style
        lea     rsi, [rip + hist_rx]
        lea     rax, [rip + hist_cpu]
        cmp     dword ptr [rip + view], V_PROCESSES
        cmove   rsi, rax
        mov     rdx, rbx
        mov     ecx, [rsp]
        mov     edi, ebp
        call    draw_graph_row
        style   C_BORDER
        say     "││"
        mov     eax, [rsp]
        mov     edx, C_GRAD_UP
        call    gradient_style
        lea     rsi, [rip + hist_tx]
        lea     rax, [rip + hist_mem]
        cmp     dword ptr [rip + view], V_PROCESSES
        cmove   rsi, rax
        mov     rdx, r12
        mov     ecx, [rsp]
        mov     edi, [rip + cols]
        sub     edi, ebp
        call    draw_graph_row
        style   C_BORDER
        say     "│"
        jmp     7b
8:      pop     rax

        mov     eax, [rip + graph_rows]
        add     eax, 3
        call    begin_line
        say     "╰─"
        cmp     dword ptr [rip + view], V_PROCESSES
        je      9f
        mov     rax, rbx
        call    put_peak
        call    .Ldt_corner
        mov     rax, r12
        call    put_peak
        jmp     10f
9:      style   C_DIM
        say     " peak "
        lea     rsi, [rip + hist_cpu]
        mov     edi, ebp
        call    hist_max
        call    put_pct
        call    .Ldt_corner
        style   C_DIM
        say     " swap "
        mov     rax, [rip + swap_used]
        call    put_kb
        say     " of "
        mov     rax, [rip + swap_total]
        call    put_kb
        say     " "
        style   C_BORDER
10:     mov     ecx, [rip + cols]
        dec     ecx
        call    hline_to
        say     "╯"
        pop     r12
        pop     rbp
        pop     rbx
        ret
.Ldt_corner:                            # end of the left panel
        style   C_BORDER
        lea     ecx, [rbp - 1]
        call    hline_to
        say     "╯╰─"
        ret

put_pct:                                # eax tenths as "12.3% "
        call    fmt_pct
        call    puts
        say     "% "
        ret

put_peak:
        push    rax
        style   C_DIM
        say     " peak "
        pop     rax
        call    put_bytes
        say     "/s "
        style   C_BORDER
        ret

gradient_style:                         # eax = graph row, edx = first colour
        push    rdx
        lea     eax, [rax*8 + 4]        # the middle of the row, in 0-7
        xor     edx, edx
        div     dword ptr [rip + graph_rows]
        pop     rdx
        add     eax, edx
        jmp     set_style

# hist_max: highest of the samples at rsi that fit in a panel edi wide.
hist_max:
        xor     eax, eax
        mov     rcx, [rip + hist_len]
        lea     edx, [rdi - 2]
        cmp     rdx, rcx
        cmova   rdx, rcx                # samples to look at
2:      test    rdx, rdx
        jz      3f
        dec     rdx
        dec     rcx
        mov     r8d, ecx
        and     r8d, HIST - 1
        mov     r8, [rsi + r8*8]
        cmp     r8, rax
        cmova   rax, r8
        jmp     2b
3:      ret

# draw_graph_row: row ecx (0 = bottom) of the bar graph for the samples at
# rsi, in a panel edi columns wide. rdx = the value of a full-height bar.
# The newest sample is on the right.
draw_graph_row:
        push    rbx
        push    rbp
        push    r12
        mov     rbx, rsi
        lea     ebp, [rdi - 2]          # columns left = age of the sample + 1
        mov     r12d, ecx
        shl     r12d, 3                 # eighths of a cell below this row
        mov     r9, rdx
        mov     eax, 1000               # do not magnify background noise
        cmp     r9, rax
        cmovb   r9, rax
        mov     r10d, [rip + graph_rows]
        shl     r10d, 3                 # eighths in a full-height bar
2:      test    ebp, ebp
        jle     5f
        mov     rcx, [rip + hist_len]
        sub     rcx, rbp
        js      4f                      # before the first sample
        and     ecx, HIST - 1
        mov     rax, [rbx + rcx*8]
        mul     r10
        div     r9
        cmp     rax, 1
        adc     rax, 0                  # a measured zero shows a baseline
        sub     eax, r12d
        jle     4f
        cmp     eax, 8
        jbe     3f
        mov     eax, 8
3:      dec     eax
        shl     eax, 16
        add     eax, G_LOW1
        call    putg
        dec     ebp
        jmp     2b
4:      mov     al, ' '
        call    putc
        dec     ebp
        jmp     2b
5:      pop     r12
        pop     rbp
        pop     rbx
        ret

# draw_summary: totals, each with a bar that shows the proportions.
draw_summary:
        cmp     dword ptr [rip + view], V_PROCESSES
        je      draw_system
        push    rbx
        lea     rbx, [rip + port_counts]
        mov     eax, [rip + graph_rows]
        add     eax, 4
        call    begin_line
        style   C_WHITE + BOLD
        say     " Open ports  "
        mov     esi, [rbx + SC_ANY*4]
        mov     edx, [rbx + SC_PRIVATE*4]
        add     edx, [rbx + SC_PUBLIC*4]
        mov     ecx, [rbx]
        mov     eax, C_RED | (C_YELLOW << 8) | (C_GREEN << 16)
        call    put_shares
        style   C_RED
        say     "● "
        mov     eax, [rbx + SC_ANY*4]
        call    put_count
        say     "wildcard      "
        style   C_YELLOW
        say     "● "
        mov     eax, [rbx + SC_PRIVATE*4]
        add     eax, [rbx + SC_PUBLIC*4]
        call    put_count
        say     "one address  "
        style   C_GREEN
        say     "● "
        mov     eax, [rbx]
        call    put_count
        say     "local"
        call    end_line

        lea     rbx, [rip + conn_counts]
        mov     eax, [rip + graph_rows]
        add     eax, 5
        call    begin_line
        style   C_WHITE + BOLD
        say     " Connections "
        mov     esi, [rbx + SC_PUBLIC*4]
        mov     edx, [rbx + SC_PRIVATE*4]
        mov     ecx, [rbx]
        add     ecx, [rbx + SC_ANY*4]
        mov     eax, C_ORANGE | (C_CYAN << 8) | (C_GREEN << 16)
        call    put_shares
        style   C_ORANGE
        say     "● "
        mov     eax, [rbx + SC_PUBLIC*4]
        call    put_count
        say     "internet      "
        style   C_CYAN
        say     "● "
        mov     eax, [rbx + SC_PRIVATE*4]
        call    put_count
        say     "private net  "
        style   C_GREEN
        say     "● "
        mov     eax, [rbx]
        add     eax, [rbx + SC_ANY*4]
        call    put_count
        say     "local"
        pop     rbx
        jmp     end_line

put_count:                              # eax in bold, the label after it plain
        push    rax
        style   C_WHITE + BOLD
        pop     rax
        call    put_dec
        style   C_TEXT
        mov     al, ' '
        jmp     putc

# put_shares: total of esi, edx and ecx, and a bar divided in that ratio.
# eax = their colours, one per byte. A share that is not 0 gets a cell.
put_shares:
        push    rax
        push    rcx
        push    rdx
        push    rsi
        lea     eax, [rsi + rdx]
        add     eax, ecx
        call    fmt_dec
        lea     r13d, [r14 + 5]
        call    putr
        mov     r13d, [rip + cols]
        pop     rsi
        pop     rdx
        pop     rcx
        pop     rax

share_bar:                              # only the bar
        push    rbx
        push    rbp
        push    r12
        push    rax                     # [rsp + 24] colours
        push    rcx
        push    rdx
        push    rsi                     # [rsp] first count
        lea     r12, [rsi + rdx]
        add     r12, rcx                # KiB totals can exceed 32 bits
        say     "  "
        mov     eax, [rip + cols]
        sub     eax, 70                 # what the texts leave free
        mov     ecx, 60
        cmp     eax, ecx
        cmova   eax, ecx
        lea     ebp, [r14 + rax]        # column after the bar
        test    r12, r12
        jnz     2f
        mov     r12d, 1
2:      xor     ebx, ebx
3:      mov     rcx, [rsp + rbx*8]
        test    rcx, rcx
        jz      5f
        movzx   eax, byte ptr [rsp + rbx + 24]
        call    set_style
        mov     eax, [rip + cols]
        sub     eax, 70
        mov     ecx, 60
        cmp     eax, ecx
        cmova   eax, ecx
        mul     qword ptr [rsp + rbx*8]
        div     r12
        cmp     eax, 1
        adc     eax, 0
        mov     ecx, eax
4:      cmp     r14d, ebp
        jae     5f
        mov     eax, G_HEAVY
        call    putg
        dec     ecx
        jnz     4b
5:      inc     ebx
        cmp     ebx, 3
        jb      3b
        style   C_BORDER                # rounding, or nothing to count
6:      cmp     r14d, ebp
        jae     7f
        mov     eax, G_HEAVY
        call    putg
        jmp     6b
7:      say     "  "
        add     rsp, 32
        pop     r12
        pop     rbp
        pop     rbx
        ret

tab_style:                              # eax = view the tab belongs to
        cmp     eax, [rip + view]
        je      2f
        style   C_DIM
        ret
2:      ground  B_ACCENT
        style   C_DARK + BOLD
        ret
tab_gap:
        ground  B_BASE
        style   C_BORDER
        mov     eax, G_HLINE
        jmp     putg

draw_tabs:
        mov     eax, [rip + list_top]
        sub     eax, 2
        call    begin_line
        style   C_BORDER
        say     "╭─"
        xor     eax, eax
        call    tab_style
        say     " 1 Connections "
        call    tab_gap
        mov     eax, 1
        call    tab_style
        say     " 2 Open ports "
        call    tab_gap
        mov     eax, 2
        call    tab_style
        say     " 3 Interfaces "
        call    tab_gap
        mov     eax, 3
        call    tab_style
        say     " 4 Processes "
        call    tab_gap
        dec     r13d                    # keep the corner free
        mov     eax, [rip + filter_len]
        or      eax, [rip + typing]
        jz      2f
        style   C_YELLOW + BOLD
        say     " /"
        lea     rsi, [rip + filter]
        mov     ecx, FILTER_MAX
        call    puts_safe
        say     " "
        jmp     .Ldb_rest
2:      style   C_DIM
        cmp     dword ptr [rip + view], V_PROCESSES
        je      .Ldb_processes
        cmp     dword ptr [rip + view], V_CONNECTIONS
        jne     .Ldb_local
        mov     eax, [rip + sort_mode]
        cmp     eax, 1
        je      3f
        ja      4f
        say     " by traffic "
        jmp     .Ldb_local
3:      say     " by process "
        jmp     .Ldb_local
4:      say     " by remote port "
        jmp     .Ldb_local
.Ldb_processes:
        mov     eax, [rip + proc_sort]
        cmp     eax, 1
        jb      6f
        je      7f
        cmp     eax, 2
        je      8f
        say     " by name "
        jmp     .Ldb_rest
6:      say     " by CPU "
        jmp     .Ldb_rest
7:      say     " by memory "
        jmp     .Ldb_rest
8:      say     " by pid "
        jmp     .Ldb_rest
.Ldb_local:
        cmp     dword ptr [rip + view], V_INTERFACES
        je      .Ldb_rest
        cmp     dword ptr [rip + hide_local], 0
        je      .Ldb_rest
        style   C_ORANGE
        say     " local hidden "
.Ldb_rest:
        style   C_BORDER
        mov     ecx, [rip + cols]
        dec     ecx
        call    hline_to
        say     "╮"
        ret

# flex_width: eax = columns left for the address field when the other
# fields take edi columns, at most 48.
flex_width:
        mov     eax, [rip + cols]
        sub     eax, 2
        sub     eax, edi
        mov     ecx, 48
        cmp     eax, ecx
        cmova   eax, ecx
        ret

# draw_list: column titles and the rows of the current view.
draw_list:
        push    rbx
        push    rbp
        push    r12
        # Scroll so that the selected row is visible.
        mov     ebp, [rip + list_rows]
        mov     rax, [rip + top]
        mov     rcx, [rip + sel]
        cmp     rcx, rax
        cmovb   rax, rcx
        mov     rdx, rcx
        sub     rdx, rbp
        inc     rdx                     # smallest top that shows the row
        cmp     rax, rdx
        cmovl   rax, rdx
        xor     ecx, ecx
        mov     rdx, [rip + nitems]
        sub     rdx, rbp                # no empty rows below the last one
        cmovs   rdx, rcx
        cmp     rax, rdx
        cmova   rax, rdx
        mov     [rip + top], rax
        mov     r12, rax

        mov     eax, [rip + list_top]
        dec     eax
        call    open_row
        ground  B_BAR
        style   C_DIM + BOLD
        mov     eax, [rip + view]
        lea     rcx, [rip + header_fns]
        call    [rcx + rax*8]
        call    close_row

        xor     ebp, ebp
.Ldl_row:
        cmp     ebp, [rip + list_rows]
        jae     .Ldl_done
        mov     eax, [rip + list_top]
        add     eax, ebp
        cmp     r12, [rip + nitems]
        jae     .Ldl_blank
        cmp     r12, [rip + sel]
        je      5f
        call    open_row
        mov     eax, r12d
        and     eax, B_ZEBRA
        jmp     8f
5:      call    begin_line              # mark the selected row on the border
        style   C_BLUE + BOLD
        say     "┃"
        call    enter_panel
        mov     eax, B_SELECT
8:      mov     [rip + cur_ground], eax
        lea     rax, [r12 + r12*2]
        lea     rbx, [rip + items]
        mov     rbx, [rbx + rax*8 + 16]
        style   C_TEXT
        mov     eax, [rip + view]
        lea     rcx, [rip + row_fns]
        call    [rcx + rax*8]
        jmp     .Ldl_end
.Ldl_blank:
        call    open_row
        test    ebp, ebp
        jnz     .Ldl_end
        style   C_DIM
        cmp     dword ptr [rip + view], V_PROCESSES
        jne     9f
        cmp     dword ptr [rip + proc_tick], 0
        jne     9f
        say     "  Processes not sampled. Resume to load the list."
        jmp     .Ldl_end
9:
        say     "  Nothing to show"
.Ldl_end:
        call    close_row
        call    scroll_thumb
        inc     r12
        inc     ebp
        jmp     .Ldl_row
.Ldl_done:
        pop     r12
        pop     rbp
        pop     rbx
        ret

# scroll_thumb: replace the right border just drawn in list row ebp by the
# scroll bar where it belongs. Rows t with
# top <= t * nitems / list_rows < top + list_rows are part of the thumb.
scroll_thumb:
        mov     ecx, [rip + list_rows]
        cmp     rcx, [rip + nitems]
        jae     2f
        mov     eax, ebp
        mul     qword ptr [rip + nitems]
        div     rcx
        sub     rax, [rip + top]
        jb      2f
        cmp     rax, rcx
        jae     2f
        sub     r15, 3
        dec     r14d
        style   C_BLUE
        say     "┃"
2:      ret

# Connections. Wider screens also show the activity, pid and service.
conn_flex:                              # width of the remote address field
        mov     edi, 57
        cmp     dword ptr [rip + cols], MEDIUM_COLS
        jb      flex_width
        mov     edi, 57 + 9
        cmp     dword ptr [rip + cols], WIDE_COLS
        jb      flex_width
        mov     edi, 57 + 17 + 8 + 12
        jmp     flex_width

conn_header:
        field   2
        field   5
        say     "TYPE"
        field   13
        say     "PROCESS"
        cmp     dword ptr [rip + cols], WIDE_COLS
        jb      2f
        field   8
        sayr    "PID"
2:      field   6
        sayr    "PORT"
        field   4
        call    conn_flex
        call    field_start
        say     "REMOTE ADDRESS"
        cmp     dword ptr [rip + cols], WIDE_COLS
        jb      3f
        field   12
        say     "SERVICE"
3:      field   9
        say     "STATE"
        field   9
        sayr    "DOWN/s"
        field   9
        sayr    "UP/s"
        cmp     dword ptr [rip + cols], MEDIUM_COLS
        jb      4f
        field   17
        say     "ACTIVITY"
4:      ret

conn_row:
        call    put_mark
        call    proto_cell
        mov     eax, 13
        call    process_cell
        cmp     dword ptr [rip + cols], WIDE_COLS
        jb      2f
        field   8
        style   C_DIM
        call    put_pid_cell
2:      field   6
        style   C_TEXT
        movzx   eax, word ptr [rbx + R_SPORT]
        call    fmt_dec
        call    putr
        field   4
        movzx   eax, byte ptr [rbx + R_SCOPE]
        mov     ecx, C_GREEN
        cmp     eax, SC_PRIVATE
        mov     edx, C_CYAN
        cmove   ecx, edx
        cmp     eax, SC_PUBLIC
        mov     edx, C_ORANGE
        cmove   ecx, edx
        mov     eax, ecx
        call    set_style
        test    byte ptr [rbx + R_FLAGS], F_INBOUND
        jz      3f
        say     "←──"
        jmp     4f
3:      say     "──→"
4:      call    conn_flex
        call    field_start
        call    put_remote
        cmp     dword ptr [rip + cols], WIDE_COLS
        jb      5f
        field   12
        style   C_TEAL
        call    put_service
5:      field   9
        movzx   ecx, byte ptr [rbx + R_STATE]
        cmp     ecx, 12
        jbe     6f
        xor     ecx, ecx
6:      push    rcx
        lea     rdx, [rip + state_colors]
        movzx   eax, byte ptr [rdx + rcx]
        call    set_style
        pop     rcx
        lea     rsi, [rip + state_names]
        mov     rsi, [rsi + rcx*8]
        call    puts
        field   9
        mov     rax, [rbx + R_RXRATE]
        call    put_rate_cell
        field   9
        mov     rax, [rbx + R_TXRATE]
        call    put_rate_cell
        cmp     dword ptr [rip + cols], MEDIUM_COLS
        jb      7f
        cmp     byte ptr [rbx + R_PROTO], PROTO_TCP
        jne     7f
        call    activity_width
        push    rax
        inc     eax
        call    field_start
        pop     rcx
        mov     rdx, [rbx + R_HIST]
        call    put_activity
7:      ret

# put_activity: graph of the last ecx activity levels in rdx, the newest on
# the right.
put_activity:
        push    rbp
        push    r12
        mov     rbp, rdx
        mov     r12d, ecx
2:      dec     r12d
        js      3f
        mov     rdx, rbp
        lea     ecx, [r12*4]
        shr     rdx, cl
        and     edx, 15
        push    rdx
        lea     rcx, [rip + level_colors]
        movzx   eax, byte ptr [rcx + rdx]
        call    set_style
        pop     rax
        cmp     eax, 1
        adc     eax, -1                 # levels 0 and 1 use the lowest block
        shl     eax, 16
        add     eax, G_LOW1
        call    putg
        jmp     2b
3:      pop     r12
        pop     rbp
        ret

# Open ports. Wider screens also show the user and number of connections.
port_flex:
        mov     edi, 63
        cmp     dword ptr [rip + cols], WIDE_COLS
        jb      flex_width
        mov     edi, 63 + 14 + 7
        jmp     flex_width

port_header:
        field   2
        field   15
        say     "BIND SCOPE"
        field   5
        say     "TYPE"
        field   6
        sayr    "PORT"
        field   11
        say     "SERVICE"
        field   16
        say     "PROCESS"
        field   8
        sayr    "PID"
        cmp     dword ptr [rip + cols], WIDE_COLS
        jb      2f
        field   14
        say     "USER"
        field   7
        sayr    "CONNS"
2:      call    port_flex
        call    field_start
        say     "ADDRESS"
        ret

port_row:
        call    put_mark
        field   15
        movzx   eax, byte ptr [rbx + R_SCOPE]
        cmp     eax, SC_LOOP
        je      2f
        cmp     eax, SC_ANY
        je      3f
        style   C_YELLOW
        say     "● One address"
        jmp     4f
2:      style   C_GREEN
        say     "● Local only"
        jmp     4f
3:      style   C_RED
        cmp     dword ptr [rbx + R_IFINDEX], 0
        je      3f
        say     "● One device"
        jmp     4f
3:
        say     "● All networks"
4:      call    proto_cell
        field   6
        style   C_WHITE + BOLD
        movzx   eax, word ptr [rbx + R_SPORT]
        call    fmt_dec
        call    putr
        field   11
        style   C_TEAL
        call    put_service
        mov     eax, 16
        call    process_cell
        field   8
        style   C_DIM
        call    put_pid_cell
        cmp     dword ptr [rip + cols], WIDE_COLS
        jb      5f
        field   14
        style   C_PURPLE
        mov     eax, [rbx + R_UID]
        call    put_user
        field   7
        style   C_TEXT
        mov     eax, [rbx + R_CONNECTIONS]
        call    fmt_dec
        call    putr
5:      call    port_flex
        call    field_start
        style   C_TEXT
        lea     rsi, [rbx + R_SADDR]
        jmp     put_addr

iface_header:
        field   2
        field   17
        say     "INTERFACE"
        field   10
        sayr    "DOWN/s"
        field   10
        sayr    "UP/s"
        field   12
        sayr    "RECEIVED"
        field   10
        sayr    "SENT"
        field   14
        sayr    "ERRORS+DROPS"
        ret

iface_row:
        field   2
        cmp     dword ptr [rbx + I_DEFAULT], 0
        je      2f
        style   C_GREEN + BOLD
        say     "*"
2:      field   17
        style   C_CYAN + BOLD
        lea     rsi, [rbx + I_NAME]
        mov     ecx, 16
        call    puts_safe
        field   10
        mov     rax, [rbx + I_RXRATE]
        call    put_rate_cell
        field   10
        mov     rax, [rbx + I_TXRATE]
        call    put_rate_cell
        field   12
        style   C_TEXT
        mov     rax, [rbx + I_RX]
        call    fmt_bytes
        call    putr
        field   10
        mov     rax, [rbx + I_TX]
        call    fmt_bytes
        call    putr
        field   14
        mov     rcx, [rbx + I_ERRS]
        mov     eax, C_DIM
        mov     edx, C_ORANGE
        test    rcx, rcx
        cmovnz  eax, edx
        call    set_style
        mov     rax, [rbx + I_ERRS]
        call    fmt_dec
        jmp     putr

put_exe:                                # program file of process eax
        lea     rsi, [rip + s_exe]
        call    proc_path
        lea     rsi, [rip + linkbuf]
        mov     edx, 1000
        sys     SYS_readlink
        mov     ecx, eax
        lea     rsi, [rip + linkbuf]
        test    eax, eax
        jg      puts_safe
        say     "not visible, run with sudo to see it"
        ret

put_cmdline:                            # command line of process eax
        lea     rsi, [rip + s_cmdline]
        call    proc_path
        lea     rsi, [rip + filebuf]
        call    read_file
        lea     rsi, [rip + filebuf]
        mov     rcx, rax
2:      test    rcx, rcx                # arguments are separated by 0 bytes
        jz      3f
        dec     rcx
        cmp     byte ptr [rsi + rcx], 0
        jne     2b
        mov     byte ptr [rsi + rcx], ' '
        jmp     2b
3:      mov     ecx, eax
        jmp     puts_safe

detail_row:                             # eax = 0-3
        add     eax, [rip + rows]
        sub     eax, 5
        jmp     open_row

.macro label text                       # name of a detail, then normal text
        style   C_DIM
        say     "\text"
        style   C_TEXT
.endm

# draw_details: four rows about the selected entry, rbx.
draw_details:
        push    rbx
        mov     eax, [rip + rows]
        sub     eax, 6
        call    begin_line
        style   C_BORDER
        say     "├─"
        style   C_DIM + BOLD
        say     " DETAILS "
        style   C_BORDER
        mov     ecx, [rip + cols]
        dec     ecx
        call    hline_to
        say     "┤"

        xor     eax, eax
        call    detail_row
        mov     rax, [rip + sel]
        cmp     rax, [rip + nitems]
        jae     .Ldt_blank
        lea     rax, [rax + rax*2]
        lea     rbx, [rip + items]
        mov     rbx, [rbx + rax*8 + 16]
        cmp     dword ptr [rip + view], V_INTERFACES
        jb      .Ldt_socket
        je      2f
        call    proc_details
        jmp     .Ldt_end
2:
        say     " * holds the default route. The graphs show the traffic of these interfaces."
        call    close_row
        mov     eax, 1
        call    detail_row
        style   C_DIM
        say     " Without a default route, the graphs show every interface except loopback."
        call    close_row
        mov     eax, 2
        call    detail_row
        call    close_row
        mov     eax, 3
        call    detail_row
        jmp     .Ldt_end
.Ldt_blank:
        call    close_row
        mov     eax, 1
        call    detail_row
        call    close_row
        mov     eax, 2
        call    detail_row
        call    close_row
        mov     eax, 3
        call    detail_row
        jmp     .Ldt_end

.Ldt_socket:
        label   " Process  "
        cmp     dword ptr [rbx + R_PID], 0
        jne     .Ldt_process
        cmp     dword ptr [rbx + R_INODE], 0
        je      5f
        style   C_YELLOW
        say     "owner not visible"
        jmp     6f
5:      say     "none, the kernel holds this socket"
6:      label   "   user "
        mov     eax, [rbx + R_UID]
        call    put_user
        call    close_row
        mov     eax, 1
        call    detail_row
        jmp     .Ldt_addresses

.Ldt_process:
        style   C_WHITE + BOLD
        call    put_process
        label   "   pid "
        mov     eax, [rbx + R_PID]
        call    put_dec
        label   "   user "
        mov     eax, [rbx + R_UID]
        call    put_user
        say     "   "
        style   C_CYAN
        mov     eax, [rbx + R_PID]
        call    put_exe
        call    close_row

        mov     eax, 1
        call    detail_row
        label   " Command  "
        mov     eax, [rbx + R_PID]
        call    put_cmdline

.Ldt_addresses:
        call    close_row
        mov     eax, 2
        call    detail_row
        test    byte ptr [rbx + R_FLAGS], F_LISTEN
        jnz     .Ldt_listener
        label   " Address  "
        call    put_local
        style   C_BLUE + BOLD
        test    byte ptr [rbx + R_FLAGS], F_INBOUND
        jz      2f
        say     " ←── "
        jmp     3f
2:      say     " ──→ "
3:      style   C_TEXT
        call    put_remote
        say     "   "
        style   C_TEAL
        call    put_service
        call    close_row
        mov     eax, 3
        call    detail_row
        label   " Traffic  "
        cmp     byte ptr [rbx + R_PROTO], PROTO_TCP
        je      4f
        say     "not counted by the kernel for UDP"
        jmp     .Ldt_end
4:      test    byte ptr [rbx + R_FLAGS], F_TCP_INFO
        jnz     4f
        say     "TCP statistics unavailable"
        jmp     .Ldt_end
4:      mov     rax, [rbx + R_RX]
        call    put_bytes
        label   " in  "
        mov     rax, [rbx + R_TX]
        call    put_bytes
        label   " out   round trip "
        mov     eax, [rbx + R_RTT]
        call    put_ms
        label   "   queued "
        mov     eax, [rbx + R_RQ]
        call    put_bytes
        label   " in  "
        mov     eax, [rbx + R_WQ]
        call    put_bytes
        label   " out"
        jmp     .Ldt_end

.Ldt_listener:
        label   " Access   "
        cmp     dword ptr [rbx + R_IFINDEX], 0
        je      4f
        say     "Bound to interface index "
        mov     eax, [rbx + R_IFINDEX]
        call    put_dec
        say     ". Reachability is not tested."
        jmp     8f
4:
        movzx   eax, byte ptr [rbx + R_SCOPE]
        cmp     eax, SC_LOOP
        je      5f
        cmp     eax, SC_ANY
        je      6f
        say     "Computers that reach this address can connect, unless a firewall"
        jmp     7f
5:      say     "Only programs on this computer can connect."
        jmp     8f
6:      say     "Other computers can connect on any network, unless a firewall"
7:      say     " blocks it."
8:      call    close_row
        mov     eax, 3
        call    detail_row
        call    is_risky
        jz      .Ldt_end
        style   C_RED + BOLD
        say     " Check    "
        call    put_service
        style   C_TEXT
        say     " should rarely be reachable from other computers."
.Ldt_end:
        call    close_row
        mov     eax, [rip + rows]
        dec     eax
        call    begin_line
        say     "╰"
        mov     ecx, [rip + cols]
        dec     ecx
        call    hline_to
        say     "╯"
        pop     rbx
        ret

# ------------------------------------------------------------- process view

fmt_pct:                                # eax tenths of a percent as "12.3"
        lea     rdi, [rip + numbuf_end]
        xor     edx, edx
        mov     ecx, 10
        div     ecx
        sub     rdi, 2
        mov     byte ptr [rdi], '.'
        add     dl, '0'
        mov     [rdi + 1], dl
        call    digits
        mov     rsi, rdi
        ret

fmt_time:                               # rax seconds as "1:02:03"
        lea     rdi, [rip + numbuf_end]
        mov     r8d, 2
2:      xor     edx, edx
        mov     ecx, 60
        div     rcx
        mov     r9, rax
        mov     eax, edx
        xor     edx, edx
        mov     ecx, 10
        div     ecx
        sub     rdi, 3
        mov     byte ptr [rdi], ':'
        add     al, '0'
        mov     [rdi + 1], al
        add     dl, '0'
        mov     [rdi + 2], dl
        mov     rax, r9
        dec     r8d
        jnz     2b
        call    digits
        mov     rsi, rdi
        ret

put_kb:                                 # rax kilobytes
        shl     rax, 10
        jmp     put_bytes

pct_style:                              # colour for a load of eax tenths
        mov     ecx, C_RED
        cmp     eax, 900
        jae     2f
        mov     ecx, C_ORANGE
        cmp     eax, 700
        jae     2f
        mov     ecx, C_YELLOW
        cmp     eax, 400
        jae     2f
        mov     ecx, C_GREEN
        cmp     eax, 100
        jae     2f
        mov     ecx, C_CYAN
        test    eax, eax
        jnz     2f
        mov     ecx, C_DIM
2:      mov     eax, ecx
        jmp     set_style

pct_cell:                               # eax tenths, right-aligned
        push    rax
        call    pct_style
        pop     rax
        call    fmt_pct
        jmp     putr

# draw_system: the two summary rows of the process view.
draw_system:
        push    rbx
        push    rbp
        push    r12
        mov     eax, [rip + graph_rows]
        add     eax, 4
        call    begin_line
        style   C_WHITE + BOLD
        say     " Cores       "
        mov     eax, [rip + ncpu]
        call    fmt_dec
        mov     r13d, 18
        call    putr
        mov     r13d, [rip + cols]
        say     "  "
        # One cell per core. When there are more cores than cells, a cell
        # shows the busiest core of its group.
        mov     ebp, [rip + cols]
        sub     ebp, 66
        cmp     ebp, [rip + ncpu]
        cmova   ebp, [rip + ncpu]       # cells
        xor     ebx, ebx                # cell
2:      cmp     ebx, ebp
        jae     6f
        mov     eax, ebx
        mul     dword ptr [rip + ncpu]
        div     ebp
        mov     r8d, eax                # first core of the group
        lea     eax, [rbx + 1]
        mul     dword ptr [rip + ncpu]
        div     ebp                     # first core after it
        lea     rdx, [rip + cpu_load + 4]
        xor     r12d, r12d
3:      cmp     r12d, [rdx + r8*4]
        cmovb   r12d, [rdx + r8*4]
        inc     r8d
        cmp     r8d, eax
        jb      3b
        mov     eax, r12d
        call    pct_style
        mov     eax, r12d
        shr     eax, 7                  # 0-7: one of the eight blocks
        shl     eax, 16
        add     eax, G_LOW1
        call    putg
        inc     ebx
        jmp     2b
6:      style   C_DIM
        say     "  load "
        style   C_WHITE + BOLD
        lea     rsi, [rip + load_text]
        mov     ecx, 24
        call    puts_safe
        say     "  "
        cmp     dword ptr [rip + proc_tick], 0
        je      .Ltask_count_done
        mov     rax, [rip + nproc]
        call    put_dec
        style   C_TEXT
        say     " tasks  "
.Ltask_count_done:
        style   C_DIM
        say     "up "
        style   C_TEXT
        mov     rax, [rip + uptime]
        xor     edx, edx
        mov     ecx, 60
        div     rcx                     # minutes
        xor     edx, edx
        div     rcx                     # hours, minutes
        cmp     rax, 24
        jae     7f
        push    rdx
        call    put_dec
        say     "h "
        pop     rax
        call    put_dec
        say     "m"
        jmp     8f
7:      xor     edx, edx
        mov     ecx, 24
        div     rcx
        push    rdx
        call    put_dec
        say     "d "
        pop     rax
        call    put_dec
        say     "h"
8:      call    end_line

        mov     eax, [rip + graph_rows]
        add     eax, 5
        call    begin_line
        style   C_WHITE + BOLD
        say     " Memory     "
        mov     rax, [rip + mem_total]
        shl     rax, 10
        call    fmt_bytes
        mov     r13d, 18
        call    putr
        mov     r13d, [rip + cols]
        mov     rsi, [rip + mem_used]
        mov     rdx, [rip + mem_cache]
        mov     rcx, [rip + mem_free]
        mov     eax, C_PINK | (C_PURPLE << 8) | (C_GREEN << 16)
        call    share_bar
        style   C_PINK
        say     "● "
        style   C_WHITE + BOLD
        mov     rax, [rip + mem_used]
        call    put_kb
        style   C_TEXT
        say     " used  "
        style   C_PURPLE
        say     "● "
        style   C_WHITE + BOLD
        mov     rax, [rip + mem_cache]
        call    put_kb
        style   C_TEXT
        say     " cache  "
        style   C_GREEN
        say     "● "
        style   C_WHITE + BOLD
        mov     rax, [rip + mem_free]
        call    put_kb
        style   C_TEXT
        say     " free"
        pop     r12
        pop     rbp
        pop     rbx
        jmp     end_line

proc_header:
        field   2
        field   8
        sayr    "PID"
        field   10
        say     "USER"
        field   2
        say     "S"
        field   7
        sayr    "CPU%"
        field   7
        sayr    "MEM%"
        field   8
        sayr    "MEMORY"
        field   10
        sayr    "TIME"
        cmp     dword ptr [rip + cols], MEDIUM_COLS
        jb      2f
        field   6
        sayr    "THR"
        call    activity_width
        inc     eax
        call    field_start
        say     "ACTIVITY"
2:      call    field_rest
        say     "COMMAND"
        ret

field_rest:                             # a field up to the panel border
        mov     eax, [rip + edge]
        sub     eax, [rip + fld_end]
        inc     eax
        jmp     field_start

activity_width:                         # eax = cells in the activity graph
        mov     eax, 8
        mov     ecx, 16
        cmp     dword ptr [rip + cols], WIDE_COLS
        cmovae  eax, ecx
        ret

proc_row:
        field   2
        mov     eax, [rbx + P_SEEN]
        mov     ecx, [rip + proc_tick]
        call    put_new
        field   8
        style   C_TEXT
        mov     eax, [rbx + P_PID]
        call    fmt_dec
        call    putr
        field   10
        style   C_PURPLE
        mov     eax, [rbx + P_UID]
        call    put_user
        field   2
        call    find_state
        movzx   eax, byte ptr [rax + 1]
        call    set_style
        mov     al, [rbx + P_STATE]
        call    putc
        field   7
        mov     eax, [rbx + P_CPU]
        call    pct_cell
        field   7
        mov     eax, [rbx + P_MEM]
        call    pct_cell
        field   8
        style   C_TEXT
        mov     rax, [rbx + P_RSS]
        call    fmt_bytes
        call    putr
        field   10
        style   C_DIM
        mov     rax, [rbx + P_TICKS]
        xor     edx, edx
        mov     ecx, 100
        div     rcx
        call    fmt_time
        call    putr
        cmp     dword ptr [rip + cols], MEDIUM_COLS
        jb      2f
        field   6
        style   C_BLUE
        mov     eax, [rbx + P_THREADS]
        call    fmt_dec
        call    putr
        call    activity_width
        push    rax
        inc     eax
        call    field_start
        pop     rcx
        mov     rdx, [rbx + P_HIST]
        call    put_activity
2:      call    field_rest
        mov     rax, [rbx + P_COMM]
        call    name_style
        lea     rsi, [rbx + P_COMM]
        mov     ecx, 16
        call    puts_safe
        cmp     byte ptr [rbx + P_KTHREAD], 0
        jne     3f
        style   C_DIM
        say     "  "
        mov     eax, [rbx + P_PID]
        jmp     put_cmdline
3:      ret

find_state:                             # rax = proc_states entry of record rbx
        lea     rax, [rip + proc_states]
        mov     cl, [rbx + P_STATE]
2:      cmp     byte ptr [rax], 0
        je      3f
        cmp     [rax], cl
        je      3f
        add     rax, 16
        jmp     2b
3:      ret

# proc_details: the four detail rows for the process at rbx; the first one
# is already open and the last one is left open.
proc_details:
        push    rbp
        push    r12
        label   " Process  "
        style   C_WHITE + BOLD
        lea     rsi, [rbx + P_COMM]
        mov     ecx, 16
        call    puts_safe
        label   "   pid "
        mov     eax, [rbx + P_PID]
        call    put_dec
        label   "   parent "
        mov     eax, [rbx + P_PPID]
        call    put_dec
        label   "   user "
        mov     eax, [rbx + P_UID]
        call    put_user
        say     "   "
        call    find_state
        lea     rsi, [rax + 2]
        call    puts
        call    close_row
        mov     eax, 1
        call    detail_row
        label   " Program  "
        style   C_CYAN
        cmp     byte ptr [rbx + P_KTHREAD], 0
        je      2f
        say     "part of the kernel"
        jmp     3f
2:      mov     eax, [rbx + P_PID]
        call    put_exe
3:      call    close_row
        mov     eax, 2
        call    detail_row
        label   " Command  "
        mov     eax, [rbx + P_PID]
        call    put_cmdline
        call    close_row
        mov     eax, 3
        call    detail_row
        label   " Usage    CPU "
        mov     eax, [rbx + P_CPU]
        call    fmt_pct
        call    puts
        say     "%"
        label   "  memory "
        mov     rax, [rbx + P_RSS]
        call    put_bytes
        label   "  threads "
        mov     eax, [rbx + P_THREADS]
        call    put_dec
        say     "   "
        xor     ebp, ebp                # connections
        xor     r12d, r12d              # open ports
        mov     eax, [rbx + P_PID]
        mov     rdx, [rip + recs_cur]
        mov     rcx, [rip + ncur]
4:      test    rcx, rcx
        jz      6f
        cmp     [rdx + R_PID], eax
        jne     5f
        inc     ebp
        test    byte ptr [rdx + R_FLAGS], F_LISTEN
        jz      5f
        dec     ebp
        inc     r12d
5:      add     rdx, R_SIZE
        dec     rcx
        jmp     4b
6:      mov     eax, ebp
        call    put_dec
        label   " connections  "
        mov     eax, r12d
        call    put_dec
        label   " open ports"
        pop     r12
        pop     rbp
        ret

.macro key name, text
        style   C_BLUE + BOLD
        say     " \name "
        style   C_DIM
        say     "\text "
.endm

draw_keys:
        mov     eax, [rip + rows]
        call    begin_line
        ground  B_BAR
        cmp     dword ptr [rip + typing], 0
        je      2f
        style   C_YELLOW + BOLD
        say     " Filter: "
        style   C_WHITE + BOLD
        lea     rsi, [rip + filter]
        mov     ecx, FILTER_MAX
        call    puts_safe
        say     "█  "
        key     "Enter", "keep"
        key     "Esc", "clear"
        call    end_line
        ground  B_BASE
        ret
2:      key     "q", "quit"
        key     "Tab", "view"
        key     "↑↓", "select"
        key     "/", "filter"
        cmp     dword ptr [rip + view], V_CONNECTIONS
        je      3f
        cmp     dword ptr [rip + view], V_PROCESSES
        jne     4f
3:
        key     "s", "sort"
4:      cmp     dword ptr [rip + view], V_PORTS
        ja      5f
        key     "l", "local"
5:
        key     "p", "pause"
        style   C_GREEN + BOLD
        say     " + "
        style   C_DIM
        say     "new "
        style   C_RED + BOLD
        say     " ! "
        style   C_DIM
        say     "check"
        call    end_line
        ground  B_BASE
        ret

        .section .note.GNU-stack, "", @progbits
