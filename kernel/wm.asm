; ---- M12 framebuffer primitives (leaf routines; the FB is RAM-backed, so
; these are plain memory loops). Contracts:
;   fb_fill_rect(R1=base, R2=x, R3=y, R4=w, R5=h, R6=color)
;       clobbers R1..R3, R5; preserves R4, R6, R7, R8
;   fb_blit(R1=src, R2=dstbase, R3=x, R4=y, R5=w, R6=h)
;       clobbers R1..R4, R6; preserves R5, R7, R8 (w parked on the stack)

fb_fill_rect:
    MULI R3, R3, FB_ROW
    ADD R1, R1, R3
    ADD R1, R1, R2                   ; R1 = row0 start = base + y*320 + x
    ADD R2, R5, R0                   ; R2 = rows left
fbr_row:
    ADD R5, R4, R0                   ; R5 = cols left
fbr_col:
    STT R1, R6
    ADDI R1, R1, 1
    ADDI R5, R5, -1
    CMPI3 R3, R5, 0
    BRZ R3, fbr_rowdone
    JMP fbr_col
fbr_rowdone:
    SUB R1, R1, R4      ; undo the inner loop's +w (R1 = row_start + w);
                        ; the old code only added FB_ROW, so each row
                        ; drifted right by w — the full-screen clear
                        ; (w == 320) skipped every other row AND ran
                        ; rows 100..199 past FB_END, trashing WBUF0
                        ; and ~28 KB beyond it (measured).
    ADDI R1, R1, FB_ROW
    ADDI R2, R2, -1
    CMPI3 R3, R2, 0
    BRZ R3, fbr_done
    JMP fbr_row
fbr_done:
    ret

fb_blit:
    push R5                          ; w parked: rows re-seek dst with it
    MULI R4, R4, FB_ROW
    ADD R2, R2, R4
    ADD R2, R2, R3                   ; R2 = dst row0 = dstbase + y*320 + x
fbl_row:
    LDW R5, R8                       ; cols = w
fbl_col:
    LDT R3, R1                       ; t = src[c]
    STT R2, R3                       ; dst[c] = t
    ADDI R1, R1, 1
    ADDI R2, R2, 1
    ADDI R5, R5, -1
    CMPI3 R3, R5, 0
    BRZ R3, fbl_rowdone
    JMP fbl_col
fbl_rowdone:
    LDW R3, R8                       ; w
    SUB R2, R2, R3                   ; dst back to row start
    ADDI R2, R2, FB_ROW              ; next row start
    ADDI R6, R6, -1
    CMPI3 R3, R6, 0
    BRZ R3, fbl_done
    JMP fbl_row
fbl_done:
    pop R5
    ret

; ---- M12 window manager basics: NTW (4 windows x 5 words: x, y, visible,
; focus, rsvd), wm_compose paints clear -> per-window title bar + content
; blit (focused window LAST = on top), wm_main is the desktop thread: polls
; the mouse device, click-to-focus (hit-test top-down), drag moves the
; focused window, recompose on change. 1 bpp: focused title = solid bar,
; unfocused = outline rows only. Included from kernel.asm.

wm_compose:
    ; IRQs off for the whole compose (M12): a timer preemption mid-frame
    ; left the framebuffer half-painted (torn desktop). PSW = mode + 3*irq
    ; with mode=1 (kernel), irq=-1 -> -2. Re-enabled at wc_done.
    LDI R1, -2
    CSRW PSW, R1
    ; Save the caller's return address: this function makes nested calls
    ; (fb_fill_rect / fb_blit) and every JAL overwrites R7. Without this,
    ; wc_done's `ret` jumped back INTO the compose (the last nested call
    ; site) instead of returning to wm_init — the desktop thread spun in
    ; wc_pass forever (WM_I ran away unbounded, every timer trap parked a
    ; frame on the WM static park slots at EPT+372..396, corrupting
    ; WM_DRAG/WM_CHG). Measured, then fixed.
    push R7
    ; Sync WM_FOCUS into the NTW focus words. The compose selects windows
    ; by `foc == pass` read from the slots (+9), so a click that only
    ; flips the WM_FOCUS variable repainted the OLD focus forever — the
    ; desktop never showed the new focused window and the slot flag
    ; (NTW + slot*15 + 9) never followed the click. foc[i] = (i == focus).
    const R1, WM_FOCUS
    LDW R2, R1                       ; R2 = focused slot 0..3
    LDI R3, 0                        ; i
wm_sync:
    MULI R4, R3, 15
    const R5, NTW
    ADD R4, R5, R4
    LEA R4, R4, 9
    CMP3 R5, R3, R2                  ; i - focus
    LDI R6, 0
    BRNZ R5, wm_sync_st
    LDI R6, 1
wm_sync_st:
    STW R4, R6
    ADDI R3, R3, 1
    CMPI3 R5, R3, 4
    BRN R5, wm_sync
    const R1, FB_RAM
    LDI R2, 0
    LDI R3, 0
    LDI R4, FB_W
    LDI R5, FB_H
    LDI R6, 0
    call fb_fill_rect                ; clear
    ; Init pass=0, i=0 in memory
    const R1, WM_PASS
    LDI R2, 0
    STW R1, R2
    const R1, WM_I
    STW R1, R2
    ; Park blit width: NOT needed any more — fb_blit parks w via push/pop
    ; on the caller's (real) stack. The old scheme rewired R8 = WM_W (a
    ; static address) for the whole compose, so every timer trap during
    ; the wm_loop/compose phases parked the thread's trap frame on top of
    ; the WM static variables (WM_DRAG/WM_CHG/WM_W at EPT+390..396) — the
    ; saved register values appeared as garbage WM state. Keep R8 = the
    ; thread's real stack pointer throughout.
wc_pass:
    ; Reload pass and i from memory every iteration
    const R1, WM_PASS
    LDW R3, R1
    const R1, WM_I
    LDW R1, R1
    CMPI3 R5, R1, 4
    BRZP R5, wc_passdone
    MULI R2, R1, 15
    const R6, NTW
    ADD R2, R6, R2      ; slot base = NTW + i*15. R3 keeps holding `pass`:
                        ; the old code did `const R3, NTW` here, clobbering
                        ; pass, so the focus check below compared focus
                        ; against the NTW base ADDRESS (never equal) and
                        ; every window was skipped — compose ran 5000+
                        ; passes that only cleared the FB (measured).
    LEA R6, R2, 6
    LDW R6, R6
    CMPI3 R5, R6, 0
    BRZ R5, wc_next
    LEA R6, R2, 9
    LDW R6, R6
    CMP3 R5, R6, R3     ; foc == pass? (R3 = pass, preserved)
    BRNZ R5, wc_next
    LDW R4, R2
    LEA R5, R2, 3
    LDW R5, R5
    ; dark title bar
    const R1, FB_RAM
    ADD R2, R4, R0
    ADD R3, R5, R0
    LDI R4, WIN_W
    LDI R5, WIN_TB
    LDI R6, 0
    call fb_fill_rect
    ; lit top row
    const R1, WM_I
    LDW R1, R1
    MULI R2, R1, 15
    const R3, NTW
    ADD R2, R3, R2
    LDW R4, R2
    LEA R5, R2, 3
    LDW R5, R5
    const R1, FB_RAM
    ADD R2, R4, R0
    ADD R3, R5, R0
    LDI R4, WIN_W
    LDI R5, 1
    LDI R6, 1
    call fb_fill_rect
    ; lit bottom row
    const R1, WM_I
    LDW R1, R1
    MULI R2, R1, 15
    const R3, NTW
    ADD R2, R3, R2
    LDW R4, R2
    LEA R5, R2, 3
    LDW R5, R5
    const R1, FB_RAM
    ADD R2, R4, R0
    ADDI R3, R5, 7
    LDI R4, WIN_W
    LDI R5, 1
    LDI R6, 1
    call fb_fill_rect
    ; focused solid bar
    const R1, WM_I
    LDW R1, R1
    MULI R2, R1, 15
    const R3, NTW
    ADD R2, R3, R2
    LEA R6, R2, 9
    LDW R6, R6
    CMPI3 R3, R6, 1
    BRNZ R3, wc_content
    LDW R4, R2
    LEA R5, R2, 3
    LDW R5, R5
    const R1, FB_RAM
    ADD R2, R4, R0
    ADDI R3, R5, 1
    LDI R4, 94
    LDI R5, 6
    LDI R6, 1
    call fb_fill_rect
wc_content:
    const R1, WM_I
    LDW R1, R1
    MULI R1, R1, WBUF_STR
    const R2, WBUF0
    ADD R1, R2, R1
    const R2, WM_I
    LDW R2, R2
    MULI R2, R2, 15
    const R3, NTW
    ADD R2, R3, R2
    LDW R3, R2
    LEA R4, R2, 3
    LDW R4, R4
    const R2, FB_RAM
    ADDI R4, R4, WIN_TB
    LDI R5, WIN_W
    LDI R6, 48
    call fb_blit
wc_next:
    const R1, WM_I
    LDW R1, R1
    ADDI R1, R1, 1
    const R2, WM_I
    STW R2, R1
    JMP wc_pass
wc_passdone:
    const R1, WM_PASS
    LDW R1, R1
    CMPI3 R5, R1, 0
    BRNZ R5, wc_done
    const R1, WM_PASS
    LDI R2, 1
    STW R1, R2
    const R1, WM_I                  ; reset the window index for pass 1 —
    LDI R2, 0                       ; without this the pass-1 loop re-enters
    STW R1, R2                      ; wc_pass with i still 4 and exits at
    JMP wc_pass                     ; once: the focused window never painted.
wc_done:
    ; re-enable IRQs: mode=1, irq=+1 -> PSW = 1 + 3*1 = 4
    LDI R1, 4
    CSRW PSW, R1
    pop R7              ; restore the caller's return address (see entry)
    ret

wm_paint_demo:                       ; 3 demo contents: halves / vertical / diagonal
    ; slot 0 at WBUF0: top half lit
    const R1, WBUF0
    LDI R3, 0
wpd0_row:
    LDI R2, 0
wpd0_col:
    CMPI3 R5, R3, 24
    BRN R5, wpd0_one
    LDI R5, 0
    JMP wpd0_st
wpd0_one:
    LDI R5, 1
wpd0_st:
    MULI R4, R3, WIN_W
    ADD R4, R1, R4
    ADD R4, R4, R2
    STT R4, R5
    ADDI R2, R2, 1
    CMPI3 R5, R2, WIN_W
    BRN R5, wpd0_col
    ADDI R3, R3, 1
    CMPI3 R5, R3, 48
    BRN R5, wpd0_row
    ; slot 1 at WBUF0 + WBUF_STR: left half lit
    const R1, WBUF0 + WBUF_STR
    LDI R3, 0
wpd1_row:
    LDI R2, 0
wpd1_col:
    CMPI3 R5, R2, 48
    BRN R5, wpd1_one
    LDI R5, 0
    JMP wpd1_st
wpd1_one:
    LDI R5, 1
wpd1_st:
    MULI R4, R3, WIN_W
    ADD R4, R1, R4
    ADD R4, R4, R2
    STT R4, R5
    ADDI R2, R2, 1
    CMPI3 R5, R2, WIN_W
    BRN R5, wpd1_col
    ADDI R3, R3, 1
    CMPI3 R5, R3, 48
    BRN R5, wpd1_row
    ; slot 2 at WBUF0 + 2*WBUF_STR: diagonal (x + y < 96 lit)
    const R1, WBUF0 + 2 * WBUF_STR
    LDI R3, 0
wpd2_row:
    LDI R2, 0
wpd2_col:
    ADD R5, R2, R3
    CMPI3 R5, R5, 96
    BRN R5, wpd2_one
    LDI R5, 0
    JMP wpd2_st
wpd2_one:
    LDI R5, 1
wpd2_st:
    MULI R4, R3, WIN_W
    ADD R4, R1, R4
    ADD R4, R4, R2
    STT R4, R5
    ADDI R2, R2, 1
    CMPI3 R5, R2, WIN_W
    BRN R5, wpd2_col
    ADDI R3, R3, 1
    CMPI3 R5, R3, 48
    BRN R5, wpd2_row
    ret

wm_init:                             ; 3 demo windows: (8, 24) (120, 70) (210, 120)
    push R7              ; wm_init makes nested calls (wm_paint_demo,
                         ; wm_compose) — same link-register discipline as
                         ; wm_compose: without this, `ret` re-entered the
                         ; init body instead of returning to wm_main.
    const R2, NTW
    LDI R1, 8
    STW R2, R1
    LEA R3, R2, 3
    LDI R1, 24
    STW R3, R1
    LEA R3, R2, 6
    LDI R1, 1
    STW R3, R1
    LEA R3, R2, 9
    LDI R1, 0
    STW R3, R1
    LEA R3, R2, 12
    LDI R1, 0
    STW R3, R1
    const R2, NTW + 15
    LDI R1, 120
    STW R2, R1
    LEA R3, R2, 3
    LDI R1, 70
    STW R3, R1
    LEA R3, R2, 6
    LDI R1, 1
    STW R3, R1
    LEA R3, R2, 9
    LDI R1, 0
    STW R3, R1
    LEA R3, R2, 12
    LDI R1, 0
    STW R3, R1
    const R2, NTW + 30
    LDI R1, 210
    STW R2, R1
    LEA R3, R2, 3
    LDI R1, 120
    STW R3, R1
    LEA R3, R2, 6
    LDI R1, 1
    STW R3, R1
    LEA R3, R2, 9
    LDI R1, 1
    STW R3, R1                       ; slot 2 focused at boot
    LEA R3, R2, 12
    LDI R1, 0
    STW R3, R1
    LDI R1, 2
    const R2, WM_FOCUS
    STW R2, R1
    const R2, WM_DRAG
    LDI R1, 0
    STW R2, R1
    const R2, WM_PMB
    LDI R1, 0
    STW R2, R1
    const R2, WM_PMX
    LDI R1, 0
    STW R2, R1                       ; BSS init (D-032): uninitialized PM*
                                     ; slots read as garbage -> the desktop
                                     ; saw "mouse changed" every iteration
                                     ; and recomposed forever
    const R2, WM_PMY
    LDI R1, 0
    STW R2, R1
    call wm_paint_demo
    call wm_compose
    pop R7
    ret

wm_main:
    call wm_init
wm_loop:
    const R2, MOUSE_X
    LDW R1, R2                       ; mx
    const R2, MOUSE_Y
    LDW R3, R2                       ; my
    const R2, MOUSE_B
    LDW R4, R2                       ; mb
    LDI R7, 0                        ; changed = 0 (this thread never rets)
    ; SAFEGUARD: if PM* got corrupted by wm_compose (PMB not 0/1),
    ; re-initialize from current mouse (treat as first iteration)
    const R2, WM_PMB
    LDW R5, R2
    CMPI3 R6, R5, 0
    BRZ R6, wm_pm_ok
    CMPI3 R6, R5, 1
    BRZ R6, wm_pm_ok
    ; PMB is garbage -> first-run recovery: prime PM* from mouse
    const R2, WM_PMX
    STW R2, R1
    const R2, WM_PMY
    STW R2, R3
    const R2, WM_PMB
    STW R2, R4
    JMP wm_pm_ok
wm_pm_ok:
    const R2, WM_PMX
    LDW R5, R2
    CMP3 R6, R1, R5
    BRZ R6, wm_chkmy
    LDI R7, 1
wm_chkmy:
    const R2, WM_PMY
    LDW R5, R2
    CMP3 R6, R3, R5
    BRZ R6, wm_chkmb
    LDI R7, 1
wm_chkmb:
    const R2, WM_PMB
    LDW R5, R2
    CMP3 R6, R4, R5
    BRZ R6, wmedge
    LDI R7, 1
wmedge:
    ; press? old mb == 0 && mb == 1
    CMPI3 R6, R5, 0
    BRNZ R6, wmdrag
    CMPI3 R6, R4, 1
    BRZ R6, wmpress
    JMP wmdrag
wmpress:                             ; hit-test slots 3..0, focus first hit
    LDI R5, 3
wp_test:
    MULI R2, R5, 15
    const R6, NTW
    ADD R2, R6, R2       ; slot base via R6: R3 holds my and MUST survive —
                         ; the old `const R3, NTW` clobbered it, so the
                         ; vertical hit-test compared my against the NTW
                         ; base address and every click missed (focus and
                         ; drag never fired).
    LEA R6, R2, 6
    LDW R6, R6                       ; visible
    CMPI3 R7, R6, 0
    BRZ R7, wp_next
    LDW R6, R2                       ; x
    LEA R2, R2, 3
    LDW R2, R2                       ; y
    CMP3 R7, R1, R6                  ; mx - x
    BRN R7, wp_next
    ADDI R6, R6, WIN_W
    CMP3 R7, R1, R6                  ; mx - (x + 96)
    BRZP R7, wp_next
    CMP3 R7, R3, R2                  ; my - y (R3 = my, preserved)
    BRN R7, wp_next
    ADDI R2, R2, WIN_H
    CMP3 R7, R3, R2                  ; my - (y + 56)
    BRZP R7, wp_next
    JMP wp_hit
wp_next:
    ADDI R5, R5, -1
    CMPI3 R7, R5, -1
    BRZ R7, wp_miss
    JMP wp_test
wp_hit:
    const R2, WM_FOCUS
    STW R2, R5
    const R2, WM_DMX
    STW R2, R1                       ; drag origin: mouse
    const R2, WM_DMY
    STW R2, R3
    MULI R2, R5, 15
    const R6, NTW
    ADD R2, R6, R2
    LDW R6, R2                       ; window x
    const R2, WM_DWX
    STW R2, R6
    ; R2 no longer holds the slot base (const rewired it to WM_DWX) —
    ; recompute it, or `LEA R6, R2, 3` read the DWY slot itself (EPT+366)
    ; and stored its own stale value back: DWY stayed 0, so every drag
    ; applied only the (my - DMY) delta to the window's y (measured:
    ; DWY=0 after the click, ntw0 y moved to 30 instead of 54).
    MULI R2, R5, 15
    const R6, NTW
    ADD R2, R6, R2
    LEA R6, R2, 3
    LDW R6, R6                       ; window y
    const R2, WM_DWY
    STW R2, R6
    const R2, WM_DRAG
    LDI R1, 1
    STW R2, R1                       ; arm drag
    LDI R7, 1                        ; focus flip -> recompose
    JMP wm_park
wp_miss:
    JMP wm_park
wmdrag:                              ; drag apply: WM_DRAG == 1 && mb == 1
    const R2, WM_DRAG
    LDW R5, R2
    CMPI3 R6, R5, 1
    BRNZ R6, wm_park
    CMPI3 R6, R4, 1
    BRNZ R6, wm_park
    const R2, WM_FOCUS
    LDW R5, R2
    CMPI3 R6, R5, 0
    BRN R6, wm_park                  ; no focus -> nothing to drag
    ; ny = DWY + (my - DMY), clamp [0, 144]
    const R2, MOUSE_Y
    LDW R3, R2                       ; reload my (the hit loop clobbered R3)
    const R2, WM_DMY
    LDW R2, R2
    SUB R2, R3, R2
    const R3, WM_DWY
    LDW R3, R3
    ADD R2, R2, R3
    CMPI3 R3, R2, 0
    BRZP R3, ny_hi
    LDI R2, 0
    JMP ny_ok
ny_hi:
    CMPI3 R3, R2, 144
    BRN R3, ny_ok
    LDI R2, 144
ny_ok:
    push R2                          ; new y parked
    ; nx = DWX + (mx - DMX), clamp [0, 224]
    const R2, MOUSE_X
    LDW R1, R2                       ; reload mx
    const R2, WM_DMX
    LDW R2, R2
    SUB R1, R1, R2
    const R2, WM_DWX
    LDW R2, R2
    ADD R1, R1, R2
    CMPI3 R3, R1, 0
    BRZP R3, nx_hi
    LDI R1, 0
    JMP nx_ok
nx_hi:
    CMPI3 R3, R1, 224
    BRN R3, nx_ok
    LDI R1, 224
nx_ok:
    const R2, WM_FOCUS
    LDW R3, R2
    MULI R3, R3, 15
    const R2, NTW
    ADD R3, R2, R3
    STW R3, R1                       ; NTW[focus].x = nx
    LEA R2, R3, 3
    pop R1                           ; new y
    STW R2, R1                       ; NTW[focus].y = ny
wm_park:
    ; pm* = current (reload from the mouse device)
    const R2, MOUSE_X
    LDW R1, R2
    const R2, WM_PMX
    STW R2, R1
    const R2, MOUSE_Y
    LDW R1, R2
    const R2, WM_PMY
    STW R2, R1
    const R2, MOUSE_B
    LDW R1, R2
    const R2, WM_PMB
    STW R2, R1
    ; compose when changed or dragging
    CMPI3 R1, R7, 0
    BRNZ R1, wm_comp
    const R2, WM_DRAG
    LDW R1, R2
    CMPI3 R1, R1, 1
    BRNZ R1, wm_idle
    JMP wm_idle
wm_comp:
    call wm_compose
wm_idle:
    LDI R1, 1                        ; YIELD
    TRAP 0
    JMP wm_loop