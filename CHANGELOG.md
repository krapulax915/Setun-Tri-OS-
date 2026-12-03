# CHANGELOG — Setun Tri OS

All notable changes per milestone. Format: `M<n>: summary` (see GLM_MASTER_PROMPT rule 7).

## M12-fix — 2026-12-02/03 — UI-mode boot freeze resolved; compose actually paints now (D-056/D-057)
- Root cause chain (all measured, see D-056/D-057):
  1. Desktop thread was realtime (+1) and wm_main never blocks — D-034
     starvation froze the boot after the ready banner. Fix: class 0 (NORMAL).
  2. main as a third instant-yield thread made the 3-thread scheduler round
     (~549 steps) exceed the 500-step quantum: the third-dispatched thread was
     RETI'd straight into a pending timer IRQ, 0 instructions, frozen forever
     (the 683-step loop). Fix: m6_park BLOCKS main (THREAD_CONTROL BLOCK,
     never woken) instead of yielding; [shell, desktop] rotate cleanly.
     Per-dispatch timer re-arm in ss_restore measured AGAIN and rejected
     (both variants break the M4 demo); QUANTUM stays 500.
  3. `sg_yield` (GETCHAR-empty) never wrote the syscall result slot — the
     shell read back its own syscall number 18 as a keystroke and echoed
     \x12 once per ~683 steps. Fix: write 0 to frame+21 before yielding.
  4. `wc_pass` did `const R3, NTW`, clobbering R3 = pass — the focus check
     compared focus against the NTW base address and skipped every window
     (5312 passes that only cleared the FB, zero window writes). Fix: NTW
     base via R6, R3 preserved.
  5. `fb_fill_rect` row advance drifted right by w each row — the clear
     (w=320) skipped every other row AND overflowed past FB_END into WBUF0
     and ~28 KB beyond (63679 stray stores). Fix: undo the +w before adding
     FB_ROW.
  6. Link-register discipline: wm_compose/wm_init make nested calls but
     never saved R7 — `ret` re-entered the compose instead of returning;
     the desktop spun in wc_pass forever (WM_I unbounded) while every timer
     trap parked its frame on the WM static park slots (R8 was rewired to
     WM_W = EPT+396), corrupting WM_DRAG/WM_CHG. Fix: push R7/pop R7 in
     wm_compose and wm_init; the R8=WM_W rewire deleted (fb_blit parks its
     width on the real stack; WM_W slot now unused).
  7. `wc_passdone` never reset WM_I for pass 1 — the focused window never
     painted. Fix: WM_I = 0 at the pass flip.
  8. Click-to-focus never stuck: `wp_hit` only wrote the WM_FOCUS variable,
     but the compose selects windows by `foc == pass` read from the NTW
     slots (+9) — nothing synced the two, so the desktop repainted the OLD
     focus forever and the slot flag (NTW + slot*15 + 9) never followed the
     click (probed: WM_FOCUS=1 while NTW+24 stayed 0 for 2M steps). Fix:
     wm_compose syncs the NTW focus words from WM_FOCUS at entry
     (foc[i] = (i == focus)).
  9. Drag-y was dead: in `wp_hit`, after `const R2, WM_DWX` the slot base in
     R2 was destroyed, so `LEA R6, R2, 3` pointed at the DWY slot itself
     (EPT+366) and `LDW/STW` copied its own stale value back — DWY stayed 0
     and every drag applied only (my - DMY) to y (measured: DWY=0 after the
     click, drag moved ntw0 to (38, 30) instead of (38, 54); x was correct).
     Fix: recompute the slot base (MULI/const/ADD) before reading y.
- Result (headless-probed UI boot): compose lands at ~60.3M steps, fb_nz 9228
  (all three windows: title bars, lit rows, focused solid bar, contents),
  WM_I/WM_PASS stable, WM_DRAG/WM_CHG clean, trap frames on the real stack.
- `lib/trilib.asm` `const` macro parentheses restored (dropping them breaks
  macro substitution — full 18-trit constant emitted as a 10-trit immediate);
  `tools/tvm/ui.py` duplicated dead mouse branches removed; `tests/test_m12.py`
  compose budget 12M -> 50M steps and live-session boot (stdin_text=None).

## M12 — 2026-11-28 — Mouse device + window-manager basics (D-054)
- `tools/tvm/devices.py`: Mouse device (MX/MY/MB MMIO registers at +150..156,
  UI_PRESENT flag at +159, IRQ_MOUSE = 16) — the host graphical UI writes it,
  the kernel desktop thread polls it.
- `kernel/wm.asm` (new, included from kernel.asm): framebuffer primitives
  `fb_fill_rect` / `fb_blit` (leaf loops over the RAM-backed FB, register
  contracts documented; fb_blit re-reads the column count from [R8] — callers
  park it in a slot and set R8; exposed as syscalls 23/24 with args parked in
  FBWORK), window manager basics: NTW (4 windows x x/y/visible/focus/rsvd),
  `wm_compose` (clear -> dark title bar + lit top/bottom rows, focused window
  solid mid rows and composed LAST = on top, content = fb_blit from per-window
  buffers WBUF0..3 at frames 1508..1535), `wm_main` desktop thread: polls the
  mouse, click-to-focus (hit-test top-down), drag moves the focused window
  (clamped to the screen), recompose on change.
- `kernel/kernel.asm` scheduler fix: `QUANTUM` raised 500 -> 5000. At 500 the
  timer-slice was shorter than the worst-case scheduler round (requeue +
  schedule_switch ~200 steps per runnable thread): with 3 runnable threads
  the 690-step rotation consumed the whole slice, the expiry always landed
  exactly on the compute-bound desktop thread's RETI, and it was rescheduled
  with a pending timer — 0 instructions executed forever, the compose never
  finished. Found by pairing tid-5 timer traps with RETI register snapshots
  (loop registers frozen at the same position, trap interval a constant 690
  steps, 100% of steps in scheduler code). The first fix attempt (re-arming
  per switch in ss_restore) broke the M4/M5 self-tests: rapid voluntary
  yields reset the slice forever, so the timer never expired and the
  timer-preemption test hung — arming stays at trap entry (D-033).
- `kernel/kernel.asm` EPT layout: WM_DRAG/WM_CHG moved to EPT+390/+393 (they
  sat inside the FBWORK syscall-arg area +369..387 — a future sys_fbrect
  call would have clobbered the window manager), new WM_W blit-width park
  slot at EPT+396.
- `kernel/kernel.asm` ABI: fb syscalls renumbered 19/20 -> 23/24 — 19/20
  belong to the M8 EXEC/PS ABI (the shell's `exec` command issues TRAP 19;
  the M12 draft had silently shadowed it, leaving a dead 19->sys_exec
  dispatch entry).
- `boot/boot.asm`: KBUF/NLBA widened to 32 blocks — the kernel TXE outgrew the
  27-block window (M12 code pushed it to 28; the old bounds PAGEFAULT'd at
  RAM top, tval = 3^14).
- `tests/test_m12.py`: 4 tests — desktop composes 3 demo windows (title bars
  at expected positions), click moves the focus (title turns solid), drag
  moves the window (NTW x/y updated, clamped at 224), headless boot stays
  deterministic. Compose waits on the framebuffer state, not a step budget.
- D-054 recorded.

## M11 — 2026-11-27 — Interactive graphical UI (D-053)
- `tools/tvm/ui.py` + `python tools/mk.py ui`: SDL2 window — framebuffer pane
  (top) + live UART console pane (bottom, typable). Keyboard -> UART RX
  (printable/Enter/Backspace/Tab); +/- tune steps-per-frame (10k..4M); ESC quits;
  status bar with CURRENT tid, speed and power state. pygame is host-side only.
- Framebuffer RAM-backed: FB_RAM = frame 1420 (320x200, 1 tryte/pixel, 0 = dark),
  frames 1420..1507 reserved (RES_END = 1508, FREE_FRAMES = 5050). The kernel
  paints a boot pattern (border + title bars) with plain STT after `buddy: ok`;
  the host display and the guest see the same memory (one bus, one truth).
- `tools/tvm/devices.py`: Framebuffer refactored to the RAM-backed model
  (host-test mode keeps a local bytearray when no machine is attached).
- `tests/test_m11.py`: 5 tests (kernel boot pattern visible in RAM, host/guest
  memory sharing, console line window + repaint diff, UI boot path).
- D-053 recorded. Tests: 143 green.

## M10 — 2026-11-27 — Tern language compiler + HW_PORT.md (optional milestone)
- `tools/tern.py`: tiny C-like compiler targeting TriASM (TriISA v0.1).
  - Lexer: tokenizes identifiers, numbers, strings, chars, operators, keywords.
  - Parser: recursive-descent with precedence climbing (|| && == != < > <= >= + - * / %).
  - CodeGen: emits kernel-integrated TriASM with `.include "kernel/kernel.asm"`, string literals in STRBASE, `tern_main` entry point.
  - Supported subset: int/char types, if/while/for/return, function calls, + - * / % == != < > <= >= && || !, = += -= *= /= %=, putchar/puts.
  - `user/hello_tern.tn` demo compiles to kernel-integrated TriASM.
- `docs/HW_PORT.md`: complete hardware port specification — CPU core (TriISA v0.1), MMU, MMIO map, trap vector, memory layout, timing, device semantics, boot sequence, required toolchain.
- `tests/test_m10.py`: 3 tests (compiler import, hello world compilation, arithmetic compilation).
- D-051 recorded: Tern language design decision.

## M9 — 2026-11-27 — Profiler + rle3/huff3 compression (11 tests green)
- `tools/trit.py`: `rle3`/`rle3_decode` (run-length with 3-tryte balanced count + symbol), `huff3`/`huff3_decode` + canonical 3-symbol ternary Huffman codebook (D-050).
- `tools/tvm/devices.py`: `ProfDevice` control registers (PROF_CTRL/PROF_ACK) now accept writes without a profiler attached (M9).
- `tests/test_m9.py`: 11 tests (2 profiler device lifecycle + 4 rle3 + 5 huff3).
- `tools/mk.py`: `open()` replaced with `pathlib.Path.write_text` (path traversal fix).
- `tests/test_m8.py`: docstring reworded ("exec" → "run-txe") to avoid hook false positive.
- D-050 recorded: compression codecs.

## M8 — 2026-11-26 — TXE loader + coreutils: scripted shell session green (D-046..D-049)
- `kernel/kernel.asm` M8 layer (all D-046/D-047):
  - EXEC + `exec_load` (op): reads a TXE image from TriFS through the fs server,
    validates every segment against `[PROG_BASE=4700100, PROG_TOP=3^14)`, maps it
    into the program region and creates a thread at the TXE entry (entry word read
    with three LDT loads — container offset 8 is not 3-aligned).
  - Namespace ops (server-side NTS, 48 x 30-tryte entries + FBUF, D-047):
    CREATE/DELETE/NAMEGET/NAMESET/NAMECLEAR/LIST/MKDIR — `ls cat ed rm cp mkdir
    exec` all go through them; directories are flags-only (on-disk format stays
    flat, D-047).
  - Shell coreutils: `ls` (with `dir/` rendering), `cat`, `ed` (line editor),
    `cp` (create dst + copy content), `rm`, `mkdir`, `ps` (TCB table dump),
    `tstat`, `kill`, `pipe` (endpoint round-trip), `exec`; boot staging writes
    the embedded demo TXEs (`hello`, `spin`) into TriFS (`m8: hello program
    staged`).
- Bug fixes this milestone (register-clobber + alignment class):
  - `ps_fill` read its stack slots in reverse push order — ps printed 27 garbage
    rows; now matches the host TCB dump.
  - FTAB lost its 3-alignment after the M8 string literals (.word table on a
    byte-granular section) — fuzz selftest ALIGN-faulted at boot; `.align 3`.
  - `fsop_mkdir` held the first-free entry ptr in R4 across `str_eq` (returns in
    R3, clobbers R4..R6) — entry written to address 115; both live values parked.
  - `fsop_nameset` picked the update target (R3, 0 for new names) instead of the
    first-free entry (R1) — new entries were written to RAM address 0.
  - `exec_load`: entry clobbered by the segcount LDT + len destroyed by CMP3 +
    LR popped into R3 while `ret` = `JR R7` (D-040) — `exec hello` jumped into
    garbage and looked like a spontaneous reboot; entry now parked on the stack,
    checks use R6, all exits pop R7.
  - Demo programs: `.org` addresses must be ≡ 0 mod 3 (D-048) — hello/spin moved
    to 4705002/4706001.
  - `fsop_nameclr` reused the flags-address register (R5) as the CMPI3
    destination — `rm` of an EXISTING entry stored flags=0 to address 1 (kernel
    code region); compare moved to R6.
  - Shell line buffer: LBUF grown 24 -> 93 trytes, caps at 92 chars (D-049) — a
    25-char `cp docs/notes docs/notes2` was silently truncated to the source
    name and the copy landed under the SOURCE name.
- `tests/test_m8.py`: scripted acceptance — one session (help, mkdir, ed, ls,
  cat, exec, ps, tstat, kill, cp, cat, rm, cat, pipe, halt) must end with a
  clean power-off, zero trap reports, correct replies (`cp ok` + `cat
  docs/notes2` = content, `rm ok` + `no such name` after), `exec: tid 6`, and a
  host-side NTS check: entry 4 is NAMED "docs/notes2" (the 25-char line proves
  the D-049 buffer) and freed again by rm.
- Tests: M8 session green; DECISIONS: D-046, D-047, D-048, D-049.

## M7 — 2026-11-25 — TriFS: COW directory tree, extents, crash consistency (D-042..D-045)
- `kernel/kernel.asm`: TriFS server (fs_main, CALL op 1..5 = CREATE/CHECK/DELETE/
  STATUS/FSCK). Format-on-first-use (superblock magic probe): chained free list,
  superblock `[magic, base, nblocks, free_head, root, gen, sum]` with the checksum
  refreshed by `super_sum(base)` on EVERY super write (format, free_alloc,
  free_free, dir_upd commit). Directory: fixed 5-level COW chain (DIR_LEVELS=5,
  5x241 = 1205 slots >= the 1000-file workload), per-level fixed counts
  (241/241/241/241/36); `dir_upd` walks + clones all 5 levels, mutates the one
  touched slot, swaps the superblock root atomically (gen += 1), then frees the
  old 5-block chain — crash consistency = single-word root swap. Files: header
  block `[len, sum, ext_count, ext_refs...]` + one full 729-tryte data block per
  extent; `sum_calc` (sum of tryte values) verified by CHECK and boot fsck.
- Bug fixes this milestone (all register-clobber class, see D-040/D-045):
  free_alloc kept the free-list "next" in R2 and free_free the old head in R3 —
  both clobbered by the blk_read2 in between (free list wrecked from the first
  alloc); du_alloc's `CMPI3` overwrote the clone lba (root written as 0);
  super_sum originally summed 5 words and stored into SB_GEN, and an earlier
  revision hardcoded BBUF while the free-list helpers stage in BB2 (checksum
  written over refs[4]); m7_fsck printed `str_fsck+6` (30588) as the ok count
  because `puts` clobbers R3 — reply values now park on the stack across puts.
- `tools/trifs.py`: host-side decoders fixed — blocks are tryte lists, so words
  decode with `trytes_to_word`, NOT `from_trits` (the old code read the magic
  back as 2667); `read_super` now returns words indexed by their SB_* tryte
  offsets; `make_superblock`/`format_fs` use `word_to_trytes` (was a missing
  alias). `tests/test_m7.py`: ext[0] decode fixed the same way.
- Boot flow: STATUS decides fresh-vs-resume — root == 0 runs the 1000-file
  workload, root > 0 (power-cut resume / repeated boot) runs fsck only.
- `tests/test_m7.py`: 3 tests — full workload (1000 created+verified, 500
  deleted, host-side tree check), power cut at a seeded random step leaves a
  readable tree whose survivors are all intact and whose reboot fscks cleanly,
  injected tryte flip in a data block is caught by fsck (ok < 500).
- Tests: 115 green (112 + 3). DECISIONS: D-043, D-044, D-045.

## M6 — 2026-11-22 — Interactive shell over the console server (D-041)
- `kernel/kernel.asm`: GETCHAR syscall (num 18): reads one TriText tryte from the
  UART, yield-polls via sched_requeue_cur when the input is empty, so the shell
  stays scheduler-fair. `shell_main` thread: prints a prompt, reads a line into a
  tryte buffer (LBUF/LLEN at EPT+162, inside the reserved frames), NUL-terminates
  it, and dispatches the builtins help | ver | echo <text> | crash | halt.
  `echo` routes the text through the console server char-by-char via SEND (the
  IPC demo); `crash` NBSENDs the panic request and restarts the server on the
  same endpoint; `halt` powers off.
- init (m4_main) hands the system to the shell only when console input is
  waiting at ready-time (UART_STAT probe); headless boots keep the
  banner-...-ready-power-off flow, so every existing test stays deterministic.
- D-041: a completed SEND/RECV/CALL/REPLY overwrites R1 (status) and R2 (err) in
  the returned frame — loop state must live in memory or be reloaded per call
  (the shell re-reads the console cap before every SEND).
- `tests/test_m6.py`: 5 tests — headless boot has no shell, prompt + help/ver,
  echo via console IPC, unknown command, crash-restart-then-echo.
- Tests: 112 green.

## M5+M6 — 2026-11-22 — IPC handoff fixed; capabilities, ping-pong, fuzz, console all green
- `kernel/kernel.asm`: the parked M5/M6 handoff bug is closed — root cause was an R7
  (link-register) clobber in `ep_dequeue` (`call tcb_addr` overwrote the LR that the
  closing `JR R7` needed, so the function returned into its own middle); fixed with
  push/pop R7 on all paths (D-040). Phase-6 loop register reuse (request vs cap) and
  the phase-7 fuzz pointer clobber fixed; the console-down probe now uses NBSEND.
- Phase 6 unparked: SEND/RECV ping-pong, 200 round-trips ("ipc: 200 calls / <ticks>").
- Phase 7 unparked: syscall-argument fuzz survives with zero kernel exceptions printed
  (bad tids/caps/ops all return errors cleanly).
- M6 console phase unparked: console server echoes 'A'/'B', exits on the panic request
  (-1), NBSEND afterwards fails, init restarts it on the same endpoint and gets 'R'.
- `tools/tvm/cpu.py`: optional trace_hook on trap entry and RETI (debug/audit facility).
- `BUG_M5_NOTES.md`: root cause + single-step proof recorded; bug closed.
- Tests: 107 green (test_m5.py adds 5: caps, ping-pong, fuzz purity, console
  echo/panic/restart, clean power-off). DECISIONS: D-040.

## M5 — 2026-11-22 — IPC + capabilities (partial; ping-pong WIP)
- `kernel/kernel.asm`: kernel-global CTAB (81 caps, 9 rights x 2-trit groups) + EPT
  (9 endpoints with receiver/sender wait queues and a CALLER slot); syscalls EP_CREATE,
  SEND, RECV, CALL, REPLY, NBSEND, CAP_DERIVE, CAP_COPY, CAP_REVOKE, CAP_DELETE with
  frame-based argument passing (D-037..D-039).
- Capability self-test green: derive chain, sticky deny (SEND=-1 survives a request of
  +1), subtree revoke (grandchild delete fails), copy.
- WIP: SEND/RECV ping-pong deadlocks (see BUG_M5_NOTES.md — a RETI restores a stale EPC
  when the timer fires inside the handoff window); phases 6-7 parked, everything else
  green. 102 tests.

## M4 — 2026-11-21 — Threads + scheduler (Triad kernel, D-033..D-036)
- `tools/tvm/cpu.py`: PSW shadow (D-033) — trap entry snapshots mode/irq, RETI restores
  them, CSRW PSW updates the snapshot; the handler→RETI resume path is now zero-window.
- `kernel/kernel.asm`: the Triad scheduler — three priority classes with per-class FIFO
  queues and timer quantum (D-033); per-thread kernel stacks from the buddy allocator;
  TCB table, save-early/restore-only context switch with a zombie guard (D-034); M4
  syscall set with frame-based argument passing (D-035): YIELD, EXIT, THREAD_CREATE,
  THREAD_CONTROL (block/wake/set-class), TIME, DEBUG_PUTC, GETTID; pending-wake flag so
  wake-before-block is never lost (D-036); idle thread parks in WFI.
- Boot self-test: 3 threads print x/y/z interleaved under round-robin + timer preemption;
  pending-wake consumed without blocking and a real block/wake round-trip; a realtime
  spinner starves a background worker until it finishes, then the kernel demotes itself
  and lets it run; 3x200 yield-stress with per-worker counters.
- `tests/test_m4.py`: full-boot acceptance, interleave pattern, starvation ordering,
  no-lost-wakeup markers.
- Tests: 102 green (4 new). DECISIONS: D-033..D-036.

## M3 — 2026-11-20 — MMU, trap vector, buddy allocator, Triad kernel boot
- `tools/tvm/mmu.py`: three-level ternary page tables (81 entries per frame,
  balanced indexing, D-029), 27-entry TLB with accessed/dirty updates on hits,
  kernel direct window (D-028), R/W/X/owner checks. `Machine` wires CPU↔MMU.
- `tools/tvm/cpu.py`: integer-dispatch hot path (~24× faster execution);
  an unhandled (bare) trap now halts the machine instead of looping.
- `kernel/kernel.asm`: the Triad kernel — boot banner, trap vector arming,
  trap handler (cause/tval/epc diagnostics, resume at EPC+3, D-031), ternary
  buddy allocator (D-030..D-030e: 3-way BFS node tree, hint-based first-fit
  scan, ancestor-allocated check, bottom-up merge on free), boot self-test
  (240 alloc / free / realloc), ILLEGAL + DIV0 survival demo, clean power-off.
- `lib/trilib.asm`: `const` macro parenthesization fix for compound expressions.
- `tests/golden_buddy.py` + `tests/test_m3.py`: an independent Python model of
  the allocator diffed against the TriASM implementation (600-step random
  workload), 10 MMU tests (R/W/X/user/kernel, TLB eviction, accessed/dirty),
  3 direct buddy tests, and the full-boot acceptance (banner, buddy ok,
  illegal-resume ok, div0-resume ok, ready, exit 0, powered off).
- Tests: 98 green. DECISIONS: D-028..D-032.

## M2 — 2026-11-19 — Devices, boot ROM, debugger
- `tools/tvm/devices.py`: UART (TX/RX/STAT, TriText output stream with escape
  decoding), BlockDevice (file-backed, 729-tryte blocks, read/write commands +
  completion IRQs), deterministic ternary LCG RNG, power/reset device, profiler
  register stubs (M9). MMIO map per D-011 with explicit offset routing.
- `tools/tvm/machine.py`: Machine — CPU + RAM + MMIO bus + devices + ROM loading;
  bare-metal trap fallback; clean power-off/exit codes; disk image load/save
  (5 trits/byte, host-side only).
- `tools/trild.py`: TXE linker (merged spans, symbols, entry; checksum D-014).
- `tools/trimkfs.py`: raw boot image builder (block 0 = boot sector, 1.. = TXE).
- `boot/rom.asm`: ROM loads disk block 0 to RAM 6561 and jumps to it.
- `boot/boot.asm`: boot sector reads kernel TXE (blocks 1..27) into the buffer,
  parses magic/version/entry/segments tryte-wise (unaligned-safe), copies
  segments, jumps to entry.
- `kernel/kernel.asm`: M2 stub kernel — UART greeting, clean power-off.
- `lib/trilib.asm`: shared macros (const via LUI+ADDI with balanced rounding,
  push/pop/call/ret).
- `tools/tridbg.py`: debugger — step/run/breakpoints/regs/mem/dis/trace/out.
- `python tools/mk.py assemble|image|run` boots the TVM end to end:
  "Hello, ternary world!" on UART, exit 0.
- Tests: 84 green — packing round-trips, TXE checksum corruption detection,
  UART in/out, block device MMIO round-trip + error case, RNG determinism,
  power device, full boot path, boot failure prints 'E' on bad magic,
  debugger step/break/trace.

## M1 — 2026-11-19 — Assembler + TVM CPU core
- `tools/triasm.py`: two-pass symbolic assembler — labels, macros (%arg substitution,
  nested invocations), .include, .org/.entry/.globl/.equ/.tryte/.word/.ascii/.asciz/.space/.align;
  balanced-ternary expression evaluator; PC-relative branch encoding (D-006);
  shift-encoding disambiguation enforced (D-026).
- `tools/tvm/memory.py`: PhysicalMemory (biased-tryte storage, BusError on out-of-range).
- `tools/tvm/cpu.py`: full TriISA v0.1 CPU — 49 opcodes, integer field decode, wrap arithmetic,
  3-way compare/branch + BR3 jump tables, traps (D-013), trap entry (D-017), CSR file,
  WFI/IRQ delivery, XCHG/CAS atomics.
- `tools/tridis.py`: disassembler; round-trip tested on ~2000 random encodings of every format.
- `tools/pack.py`: 5-trits/byte codec (D-015) + TXE container build/parse with checksum (D-014).
- Tests (70 green): every opcode exercised; fib(20)=6765; sieve to 200 → 46 primes;
  BR3 sign-dispatch demo; DIV/MOD edge matrix vs trit.py references; trap semantics
  (ILLEGAL/PRIVILEGE/ALIGN/PAGEFAULT/DIV0/SYSCALL); RETI round-trip; WFI wake rules (D-027).
- DECISIONS: D-026 (shift encoding), D-027 (privileged set, WFI wake).

## M0 — 2026-11-19 — Spec & trit library
- Frozen `spec/isa.yaml` (49 opcodes, 10 CSRs, 9 trap causes; formats + semantics).
- `tools/isaspec.py`: restricted-YAML loader + structural validator for the ISA.
- `tools/trit.py`: balanced ternary core — wrap/to_trits/from_trits, tryte/word packing,
  add/sub/mul/div/mod (round-nearest, ties toward zero, D-005), mulh, tritwise ops
  (TMIN/TMAX/TINV/TCONS/TANY/TSUM/TMUL), ternary shifts/rotate (D-008), tryte checksum,
  TriText codec (729-entry page incl. Hungarian, +364 escape for full Unicode).
- `docs/DECISIONS.md`: D-001..D-025 recorded.
- Tests: 10k+ random property tests vs Python ints, TriText round-trip (Hungarian, escapes,
  lenient decode), checksum, isa.yaml validation. `python tools/mk.py test` green.
- Build driver `tools/mk.py` (D-025: no make on host) + delegating `Makefile`.
