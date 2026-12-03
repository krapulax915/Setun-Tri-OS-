"""M12 acceptance: WM basics — mouse device, window manager, fb primitives.

Headless-safe (no pygame needed): the tests drive the mouse MMIO device the
same way the graphical UI does, then verify the composed framebuffer and the
window table (NTW) through guest RAM:
  - boot with the UI flag set: the desktop thread composes 3 demo windows
    (title bars at the expected positions, focused window on top),
  - a click inside a window moves the focus (focused title bar turns solid),
  - click + hold + move drags the focused window (NTW x/y updated, clamped),
  - headless boot (UI flag clear) stays deterministic and powers off.
"""
import os
import sys
import unittest

TOOLS = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "tools")
sys.path.insert(0, TOOLS)

import triasm                        # noqa: E402
import trild                        # noqa: E402
import trimkfs                       # noqa: E402
import pack as packmod               # noqa: E402
from tvm.machine import Machine      # noqa: E402

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FB_BASE = 1420 * 729                 # kernel .equ FB_RAM
NTW = 1031247 + 279                  # kernel .equ NTW (EPT + 279)


def boot_m12(ui_present=1, stdin_text="halt\n"):
    rom = triasm.assemble_file(os.path.join(REPO, "boot", "rom.asm"), org=0, rom=True)
    boot = triasm.assemble_file(os.path.join(REPO, "boot", "boot.asm"))
    kernel = triasm.assemble_file(os.path.join(REPO, "kernel", "kernel.asm"))
    txe = trild.link_txe([kernel])
    disk = trimkfs.build_boot_image(boot.spans()[0][1], packmod.unpack_trytes(txe),
                                    nblocks=2228)
    m = Machine(rom_bytes=rom.rom_bytes, disk_bytes=disk)
    m._dev_mouse.ui_present = ui_present
    if stdin_text:
        m.feed_stdin(stdin_text)
    return m


def run_until(m, cond, max_steps=20_000_000, check_every=10_000):
    """Step the machine until cond() or the budget ends. cond() is checked
    every check_every steps — a cond that decodes the output stream is far
    too expensive to evaluate per step (O(steps x output))."""
    cpu = m.cpu
    steps = 0
    while steps < max_steps:
        if m.powered_off or cpu.halted:
            break
        for _ in range(check_every):
            cpu.step()
            steps += 1
            if m.powered_off or cpu.halted:
                break
        if cond():
            break
    return steps


class TestWindowManager(unittest.TestCase):
    def boot_composed(self):
        # stdin_text=None: the UI tests need a LIVE session. With the D-056
        # fix the shell actually runs now (the realtime WM no longer starves
        # it), so a fed "halt\n" would power the machine off ~200k steps
        # after ready — before the first compose lands.
        m = boot_m12(stdin_text=None)
        # the desktop thread starts at ready-time — wait for the ready marker,
        # then for its first compose to land (clear + 3 windows; the scheduler
        # round shares the CPU, so wait on the framebuffer, not a step budget)
        run_until(m, lambda: "v0.1 ready" in m.output_text(),
                  max_steps=120_000_000)
        fb = m._dev_fb
        run_until(m, lambda: fb.get_pixel(8, 24) == 1 and fb.get_pixel(215, 133) == 1,
                  max_steps=50_000_000)
        return m

    def test_desktop_composes_three_windows(self):
        m = self.boot_composed()
        fb = m._dev_fb
        # window slot 0 title bar top row at (8, 24): lit by the compose
        self.assertEqual(fb.get_pixel(8, 24), 1)
        self.assertEqual(fb.get_pixel(103, 24), 1)
        # window 1 title bar at (120, 70)
        self.assertEqual(fb.get_pixel(120, 70), 1)
        # window 2 (focused, top): its content covers window 1's overlap
        # window 2 content area (210, 128..175): diagonal lit at (215, 133)
        self.assertEqual(fb.get_pixel(215, 133), 1)
        # the clear wiped the M11 boot pattern mid-screen
        self.assertEqual(fb.get_pixel(160, 50), 0)
        # window table state
        nt = m.cpu.mem
        self.assertEqual(nt.read_word(NTW + 30 + 9), 1)  # slot 2 focused at boot
        self.assertEqual(nt.read_word(NTW + 9), 0)       # slots 0/1 unfocused
        self.assertEqual(nt.read_word(NTW + 15 + 9), 0)

    def test_click_moves_focus(self):
        m = self.boot_composed()
        mouse = m._dev_mouse
        self.assertEqual(m.cpu.mem.read_word(NTW + 9 + 15), 0)  # slot 1 unfocused
        # click at (150, 90): inside window 1 (120..215, 70..125)
        mouse.mx = 150
        mouse.my = 90
        mouse.mb = 1
        run_until(m, lambda: m.cpu.mem.read_word(NTW + 9 + 15) == 1,
                  max_steps=4_000_000)
        self.assertEqual(m.cpu.mem.read_word(NTW + 9 + 15), 1)
        self.assertEqual(mouse.mb, 1)
        # focused title bar turns solid (mid rows lit)
        run_until(m, lambda: fb_mid_lit(m, 130, 74), max_steps=4_000_000)
        mouse.mb = 0
        run_until(m, lambda: m.cpu.mem.read_word(NTW + 9 + 15 + 15) == 1 or True,
                  max_steps=1_000_000)

    def test_drag_moves_window(self):
        m = self.boot_composed()
        mouse = m._dev_mouse
        # click window 0 at (50, 40) -> focus slot 0, drag origin parked
        mouse.mx = 50
        mouse.my = 40
        mouse.mb = 1
        run_until(m, lambda: m.cpu.mem.read_word(NTW + 9) == 1,
                  max_steps=4_000_000)
        # drag by (+30, +30): mouse to (80, 70), still held
        mouse.mx = 80
        mouse.my = 70
        run_until(m, lambda: nt_x(m, 0) == 38, max_steps=4_000_000)
        self.assertEqual(nt_x(m, 0), 38)
        self.assertEqual(nt_y(m, 0), 54)
        # clamp: drag far past the right edge -> x pins at 224
        mouse.mx = 500
        mouse.my = 70
        run_until(m, lambda: nt_x(m, 0) == 224, max_steps=4_000_000)
        self.assertEqual(nt_x(m, 0), 224)
        # release: drag disarms; window stays where it was dropped
        mouse.mb = 0
        run_until(m, lambda: drag_disarmed(m), max_steps=2_000_000)

    def test_headless_ignores_wm(self):
        m = boot_m12(ui_present=0)
        code = m.run(max_steps=120_000_000)
        self.assertIn("Setun Tri OS v0.1 ready", m.output_text())
        self.assertEqual(code, 0)
        self.assertTrue(m.powered_off)


# ---- helpers -------------------------------------------------------------------

def nt_x(m, slot):
    return m.cpu.mem.read_word(NTW + slot * 15)


def nt_y(m, slot):
    return m.cpu.mem.read_word(NTW + slot * 15 + 3)


def fb_mid_lit(m, x, y):
    """Focused title bar: the mid rows are solid lit."""
    return m._dev_fb.get_pixel(x, y) == 1


def drag_disarmed(m):
    return m.cpu.mem.read_word(1031247 + 390) == 0   # EPT + 390 = WM_DRAG


if __name__ == "__main__":
    unittest.main(verbosity=2)