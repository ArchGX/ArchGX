#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Simulated IncognitoChip USB Flash HuCard for `gx-cart icflash write`
# (GXC_IC_SIM hook): the protocol from IncognitoChip's "Flash HuCard Protocol
# Specification V1.0", in FTDI framing (2 status bytes per 64-byte IN packet).
# Usage: icflash_sim.py <gx-cart>   (runs every check, exit 0 = all pass)
import os, subprocess, sys, time, zlib, random, tempfile

GXC = sys.argv[1]
CHIP = 0x100000

def cart_image(rom):
    n = len(rom)
    if n == 0x60000:
        return bytes(rom[o & 0x3FFFF] if o < 0x80000 else rom[0x40000 + (o & 0x1FFFF)] for o in range(CHIP))
    if n == 0xC0000:
        return bytes(rom[o] if o < 0xC0000 else rom[0x80000 + (o & 0x3FFFF)] for o in range(CHIP))
    if n and n & (n - 1) == 0:
        return bytes(rom[o % n] for o in range(CHIP))
    ln = min((n + 0xFFFF) & ~0xFFFF, CHIP)
    return rom + b'\xff' * (ln - n)

def rev(b):
    return int('{:08b}'.format(b)[::-1], 2)

def run(rom_bytes, args=(), header=False, faults=frozenset()):
    """faults: set of 'badsum@N', 'err@N', 'drop@N' (N = packet index)"""
    with tempfile.NamedTemporaryFile(suffix='.pce', delete=False) as f:
        if header: f.write(b'\0' * 512)
        f.write(rom_bytes); path = f.name
    to_c_r, to_c_w = os.pipe(); from_c_r, from_c_w = os.pipe()
    env = dict(os.environ, GXC_IC_SIM='%d,%d' % (to_c_r, from_c_w))
    p = subprocess.Popen([GXC, 'icflash', 'write', *args, path], env=env, pass_fds=(to_c_r, from_c_w),
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    os.close(to_c_r); os.close(from_c_w)
    mem = bytearray(b'\xff' * CHIP); erased = 0; idx = 0; buf = b''
    os.set_blocking(from_c_r, False)
    while p.poll() is None or buf:
        try:
            d = os.read(from_c_r, 4096)
            if not d and p.poll() is not None: break
            buf += d
        except BlockingIOError:
            time.sleep(0.002)
            if p.poll() is not None and len(buf) < 261: break
            continue
        while len(buf) >= 261:
            pk, buf = buf[:261], buf[261:]
            assert pk[0] == 0x5A, 'bad start byte'
            ok = (sum(pk[1:260]) & 0xFF) == pk[260]
            a = pk[1] << 16 | pk[2] << 8 | pk[3]
            if not erased: time.sleep(0.3); erased += 1          # chip erase on the first packet
            status = 1 if ok else 0
            if 'err@%d' % idx in faults: status = 0; faults = faults - {'err@%d' % idx}
            if status: mem[a:a + 256] = pk[4:260]
            rep = bytearray([0xA5, pk[1], pk[2], pk[3], status, 0])
            rep[5] = sum(rep[1:5]) & 0xFF
            if 'badsum@%d' % idx in faults: rep[5] ^= 0xFF; faults = faults - {'badsum@%d' % idx}
            if 'drop@%d' % idx in faults: faults = faults - {'drop@%d' % idx}; idx += 1; continue
            # FTDI framing: split the reply over two IN packets, each with 2 status bytes
            os.write(to_c_w, bytes([5, 0x31, 0x60]) + rep[:3])     # length byte + packet
            os.write(to_c_w, bytes([5, 0x31, 0x60]) + rep[3:])
            idx += 1
    out, err = p.communicate()
    os.close(to_c_w); os.close(from_c_r); os.unlink(path)
    return p.returncode, out.decode(), err.decode(), bytes(mem), idx

fails = 0
def check(name, cond, info=''):
    global fails
    print(('PASS ' if cond else 'FAIL ') + name + ('' if cond else ' ' + info))
    fails += not cond

random.seed(7)
r512 = bytes(random.randrange(256) for _ in range(0x80000))
rc, out, err, mem, n = run(r512)
check('512 KB: exit 0', rc == 0, err)
check('512 KB: card holds the mirrored cart image', mem == cart_image(r512))
check('512 KB: 4096 packets (whole 1 MB chip)', n == 4096, str(n))
check('512 KB: rom crc line', 'rom crc %08x size %d' % (zlib.crc32(r512), len(r512)) in out, out[:80])
check('512 KB: timing line', 'time erase ' in out and 'ms per packet' in out and '0 retries' in out, [l for l in out.splitlines() if l.startswith('time')])
check('512 KB: progress erase then write 100', 'progress erase 100' in out and out.strip().endswith('(bits inverted)') is False and 'progress write 100' in out)

r384 = bytes(random.randrange(256) for _ in range(0x60000))
rc, out, err, mem, n = run(r384, header=True)
check('384 KB with copier header: exit 0', rc == 0, err)
check('384 KB: header dropped, real-cart layout', mem == cart_image(r384))

rc, out, err, mem, n = run(r512, args=('--invert',))
check('--invert: every byte bit-reversed', rc == 0 and mem == bytes(rev(b) for b in cart_image(r512)), err)
check('--invert: rom crc is of the game itself', 'rom crc %08x' % zlib.crc32(r512) in out)

rc, out, err, mem, n = run(r512, faults=set({'badsum@5', 'err@9', 'drop@20'}))
check('reply checksum error, card error, lost reply: retried, exit 0', rc == 0, err)
check('  ... and the card still matches', mem == cart_image(r512))
check('  ... retries logged', err.count('retrying') == 3, err)

rc, out, err, mem, n = run(r512, faults=set({'err@3'}))
check('one card error then ok: exit 0', rc == 0, err)

big = bytes(0x180000)
rc, out, err, mem, n = run(big)
check('1.5 MB: exit 4, nothing sent', rc == 4 and n == 0, '%d %d' % (rc, n))

# three failures in a row on one packet: gives up with exit 1
class Always(set):
    def __contains__(self, k): return k in ('err@7', 'err@8', 'err@9')
    def __sub__(self, o): return self
rc, out, err, mem, n = run(r512, faults=Always())
check('card error 3 times on one packet: exit 1', rc == 1 and 'reported an error' in err, err)

print('all pass' if not fails else '%d failed' % fails)
sys.exit(1 if fails else 0)
