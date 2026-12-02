# loop.S - bare-metal interpreter micro benchmark (runs in M-mode, no OS).
# Three phases: ALU loop, memory loop, call/branch loop. Ends with ebreak-free
# infinite loop on "done" so the host can stop after a fixed instruction count.
    .option norvc
    .text
    .globl _start
_start:
    li   t0, 2000000          # ALU iterations
    li   a0, 1
    li   a1, 2
1:  addi a0, a0, 1
    xor  a1, a1, a0
    add  a2, a2, a1
    slli a3, a2, 3
    srli a4, a3, 2
    and  a5, a4, a1
    or   a6, a5, a0
    sub  a7, a6, a2
    addi t0, t0, -1
    bnez t0, 1b

    lla  s0, buffer
    li   t0, 1000000          # memory iterations
2:  ld   t1, 0(s0)
    ld   t2, 8(s0)
    add  t1, t1, t2
    sd   t1, 16(s0)
    lw   t3, 24(s0)
    addi t3, t3, 1
    sw   t3, 24(s0)
    lbu  t4, 32(s0)
    addi t0, t0, -1
    bnez t0, 2b

    li   s1, 500000           # call iterations
3:  mv   a0, s1
    call leaf
    addi s1, s1, -1
    bnez s1, 3b
done:
    j    done

leaf:
    andi a0, a0, 7
    beqz a0, 4f
    addi a0, a0, 3
4:  ret

    .data
    .align 6
buffer:
    .dword 1, 2, 3, 4, 5, 6, 7, 8
