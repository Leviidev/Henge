// Benchmarks: typical guest code shapes, timed natively and through the JIT
// by test_bench.c (not part of `make test`; run build/test_bench by hand).
#include "harness.h"

    .text
    .p2align 14
    .globl _bench_programs_begin
    .globl _bench_programs_finish
_bench_programs_begin:

// Calls with frames: fib(24) recursively, the way compiled code does it.
PROGRAM bench_calls
    mov x0, #24
    bl fib_b
    b 9f
fib_b:
    cmp x0, #2
    b.lo 2f
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    sub x0, x0, #1
    bl fib_b
    mov x20, x0
    sub x0, x19, #2
    bl fib_b
    add x0, x0, x20
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
2:  ret
9:
END bench_calls

// Loads and stores: read-modify-write a 8 KB buffer below SP, 256 times.
PROGRAM bench_mem
    mov x9, #256
3:  sub x1, sp, #8192
    mov x2, #1024
    mov x3, #0
4:  ldr x4, [x1]
    add x3, x3, x4
    eor x5, x3, x2
    str x5, [x1], #8
    subs x2, x2, #1
    b.ne 4b
    subs x9, x9, #1
    b.ne 3b
END bench_mem

// An interpreter loop: a jump table and BR, 300000 times.
PROGRAM bench_dispatch
    adr x10, 7f
    movz x2, #0x4, lsl #16
    movk x2, #0x93e0
    mov x5, #0
5:  and x3, x2, #3
    ldrsw x4, [x10, x3, lsl #2]
    add x4, x10, x4
    br x4
10: add x5, x5, #1
    b 6f
11: eor x5, x5, x2
    b 6f
12: lsl x6, x5, #1
    add x5, x6, x5
    b 6f
13: sub x5, x5, #7
6:  subs x2, x2, #1
    b.ne 5b
    b 8f
    .p2align 2
7:  .word 10b - 7b, 11b - 7b, 12b - 7b, 13b - 7b
8:
END bench_dispatch

// Block transitions: a two-instruction loop, one chained exit per iteration.
PROGRAM bench_loop
    movz x2, #0x10, lsl #16
1:  subs x2, x2, #1
    b.ne 1b
END bench_loop

// Stolen-register hot loop: x6, x7, x15, x28 ALU + struct accesses (JSC/clang -O2 pattern).
PROGRAM bench_stolen
    sub x28, sp, #4096
    movz x1, #0x4, lsl #16
    mov x6, #13
    mov x7, #29
    mov x15, #7
    str x6, [x28, #0]
    str x7, [x28, #8]
    str x15, [x28, #16]
1:  ldr x6, [x28, #0]
    ldr x7, [x28, #8]
    add x6, x6, x7
    eor x7, x7, x6, ror #7
    add x15, x15, x6
    add x28, x28, #0
    str x6, [x28, #0]
    str x7, [x28, #8]
    subs x1, x1, #1
    b.ne 1b
    add x0, x6, x7
    add x5, x15, x28
END bench_stolen

// Ungrouped pointer chase across 4 KB (tests software TLB fast path).
PROGRAM bench_ptrchase
    sub x1, sp, #8192
    mov x2, #0
    mov x3, #512
1:  add x4, x2, #7
    and x4, x4, #511
    add x9, x1, x4, lsl #3
    str x9, [x1, x2, lsl #3]
    add x2, x2, #1
    cmp x2, x3
    b.lo 1b
    mov x9, x1
    movz x2, #0x4, lsl #16
    mov x0, #0
2:  ldr x9, [x9]
    ldr x9, [x9]
    ldr x9, [x9]
    ldr x9, [x9]
    add x0, x0, x9
    subs x2, x2, #1
    b.ne 2b
    mov x5, x9
END bench_ptrchase

    .p2align 14 /* whole pages, or the TLB will not map the last one */
_bench_programs_finish:
