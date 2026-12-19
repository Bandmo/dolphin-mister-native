"""run.py <triangles> [seed] [env=CLEARMODE]: make a test with gctri, simulate the core, compare with the ARM maths."""
import sys, os, subprocess, struct, time
here = os.path.dirname(os.path.abspath(__file__))
os.chdir(here)
n = sys.argv[1] if len(sys.argv) > 1 else '10'
seed = sys.argv[2] if len(sys.argv) > 2 else '1'
env = dict(os.environ)
for a in sys.argv[3:]:
    if not a.startswith('+'): env[a] = '1'
# gctri_sim: fpga/test/gctri.c built for this computer with -DSIMDUMP
subprocess.run(['./gctri_sim', n, seed], check=True, env=env)
m = open('sim_mem.bin', 'rb').read()
with open('sim_mem.hex', 'w') as f:
    f.write('\n'.join('%016x' % v for v in struct.unpack('<%dQ' % (len(m) // 8), m)))
# OSS_CAD: where OSS CAD Suite was unpacked. Its bin and lib folders must both be on PATH.
OSS = os.environ.get('OSS_CAD', 'oss-cad-suite')
B = os.path.join(OSS, 'bin') + os.sep
os.environ['PATH'] = os.pathsep.join([os.path.join(OSS, 'bin'), os.path.join(OSS, 'lib'), os.environ['PATH']])
rtl = os.environ.get('RTL', '../gcdraw/rtl/cmdproc.sv')
if True or os.path.getmtime('tb.vvp') < max(os.path.getmtime(x) for x in (rtl, 'tb.sv', 'lpm_divide_sim.v')):
    subprocess.run([B + 'iverilog.exe', '-g2012', '-o', 'tb.vvp', '-s', 'tb', 'tb.sv', rtl, 'lpm_divide_sim.v'], check=True)
t = time.time()
subprocess.run([B + 'vvp.exe', '-n', 'tb.vvp'] + [a for a in sys.argv if a.startswith('+')], check=True)
print('simulated in %.0f s' % (time.time() - t))
ref = open('sim_ref.bin', 'rb').read()
R = struct.unpack('<%dI' % (640 * 480 * 2), ref)
def words(fn):
    out = []
    for l in open(fn):
        l = l.strip()
        if not l or l.startswith('//'): continue
        v = int(l, 16); out += [v & 0xffffffff, v >> 32]
    return out
P = words('sim_pic.hex'); Z = words('sim_zb.hex')
bad = [i for i in range(640 * 480) if P[i] != R[i]]
zbad = sum(1 for i in range(640 * 480) if (Z[i] & 0xffffff) != R[640 * 480 + i])
for i in bad[:8]: print('  pixel %d,%d: sim %08x, ARM %08x' % (i % 640, i // 640, P[i], R[i]))
print('pixels that differ: %d, depth values that differ: %d' % (len(bad), zbad))
