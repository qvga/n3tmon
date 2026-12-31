# common.s - used by n3tmon.s: system call numbers and the
# functions that write numbers and addresses as text.
#
# Text goes to the output position r15. r14d counts the columns written and
# nothing is written at or after column r13d.
# Functions may change rax, rcx, rdx, rsi, rdi and r8-r11; others are kept.

        .equ SYS_read, 0
        .equ SYS_write, 1
        .equ SYS_open, 2
        .equ SYS_close, 3
        .equ SYS_fstat, 5
        .equ SYS_poll, 7
        .equ SYS_rt_sigaction, 13
        .equ SYS_rt_sigreturn, 15
        .equ SYS_ioctl, 16
        .equ SYS_socket, 41
        .equ SYS_exit, 60
        .equ SYS_uname, 63
        .equ SYS_readlink, 89
        .equ SYS_geteuid, 107
        .equ SYS_getdents64, 217
        .equ SYS_clock_gettime, 228
        .equ SYS_openat, 257
        .equ SYS_readlinkat, 267
        .equ EINTR, 4

        .bss
numbuf:         .skip 32
numbuf_end:     .skip 8

        .text

putc:                                   # al = ASCII; changes no register
        cmp     r14d, r13d
        jae     2f
        mov     [r15], al
        inc     r15
        inc     r14d
2:      ret

putg:                                   # eax = the 3 bytes of a character
        cmp     r14d, r13d
        jae     2f
        mov     [r15], eax
        add     r15, 3
        inc     r14d
2:      ret

puts:                                   # trusted text at rsi
        lodsb
        test    al, al
        jz      3f
        js      2f
        call    putc
        jmp     puts
2:      mov     eax, [rsi - 1]
        and     eax, 0xffffff
        add     rsi, 2
        call    putg
        jmp     puts
3:      ret

pad_to:                                 # spaces up to column ecx
        mov     al, ' '
2:      cmp     r14d, ecx
        jae     3f
        cmp     r14d, r13d
        jae     3f
        call    putc
        jmp     2b
3:      ret

putr:                                   # rsi, right-aligned to the field end
        mov     rdx, rsi
        mov     ecx, r13d
2:      cmp     byte ptr [rdx], 0
        je      3f
        inc     rdx
        dec     ecx
        jmp     2b
3:      test    ecx, ecx
        js      4f
        call    pad_to
4:      jmp     puts

# The fmt functions leave a NUL-terminated text in numbuf and return it in rsi.

digits:                                 # write rax before rdi, backwards
        mov     ecx, 10
2:      xor     edx, edx
        div     rcx
        add     dl, '0'
        dec     rdi
        mov     [rdi], dl
        test    rax, rax
        jnz     2b
        ret

fmt_dec:
        lea     rdi, [rip + numbuf_end]
        call    digits
        mov     rsi, rdi
        ret

put_dec:
        call    fmt_dec
        jmp     puts

put_ipv4:                               # address at rsi
        push    rbx
        push    r12
        mov     rbx, rsi
        mov     r12d, 4
2:      movzx   eax, byte ptr [rbx]
        inc     rbx
        call    put_dec
        dec     r12d
        jz      3f
        mov     al, '.'
        call    putc
        jmp     2b
3:      pop     r12
        pop     rbx
        ret

put_hex16:                              # eax, without leading zeros
        mov     edx, eax
        mov     ecx, 12
2:      mov     eax, edx
        shr     eax, cl
        jnz     3f
        sub     ecx, 4
        jg      2b
        xor     ecx, ecx
3:      mov     eax, edx
        shr     eax, cl
        and     eax, 15
        add     al, '0'
        cmp     al, '9'
        jbe     4f
        add     al, 39
4:      call    putc
        sub     ecx, 4
        jns     3b
        ret

# put_ipv6: address at rsi. The longest run of two or more zero groups is
# written as "::".
put_ipv6:
        push    rbx
        push    rbp
        push    r12
        mov     rbx, rsi
        mov     r8d, -1                 # first group of the run
        mov     r9d, 1                  # its length
        xor     ecx, ecx
        xor     edx, edx
2:      cmp     word ptr [rbx + rcx*2], 0
        jne     3f
        inc     edx
        cmp     edx, r9d
        jbe     4f
        mov     r9d, edx
        lea     r8d, [rcx + 1]
        sub     r8d, edx
        jmp     4f
3:      xor     edx, edx
4:      inc     ecx
        cmp     ecx, 8
        jb      2b
        xor     ebp, ebp                # group
        xor     r12d, r12d              # 1 = write ":" first
5:      cmp     ebp, r8d
        jne     6f
        mov     al, ':'
        call    putc
        call    putc
        add     ebp, r9d
        xor     r12d, r12d
        jmp     8f
6:      test    r12d, r12d
        jz      7f
        mov     al, ':'
        call    putc
7:      movzx   eax, word ptr [rbx + rbp*2]
        xchg    al, ah
        call    put_hex16
        mov     r12d, 1
        inc     ebp
8:      cmp     ebp, 8
        jb      5b
        pop     r12
        pop     rbp
        pop     rbx
        ret
