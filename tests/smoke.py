"""End-to-end check of Script Regions in a real REAPER.

    python tests/smoke.py <project.rpp> <screenplay> [--tempo BPM] [--reaper PATH]

Copies the project to a temp folder (relative media paths made absolute),
runs the action there twice in a separate REAPER instance, first in seconds
and then snapped to bars (which also tests that the second run replaces the
first run's regions), and checks the saved projects.

Projects exported by Outtakes name each item after its line ("13 Bartender
take 3"), so for those the check is exact: every item must get a region for
its own line.
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def absolutize(rpp_text, base):
    def fix(m):
        q, path = m.group(1), m.group(2)
        if not os.path.isabs(path):
            path = os.path.normpath(os.path.join(base, path))
        return f'FILE {q}{path}{q}'
    return re.sub(r'FILE (["\'`])(.*?)\1', fix, rpp_text)


def items(rpp):
    out = []
    for m in re.finditer(r'<ITEM\b(.*?)\n    >', rpp, re.S):
        body = m.group(1)
        pos = float(re.search(r'POSITION ([\d.e-]+)', body).group(1))
        ln = float(re.search(r'LENGTH ([\d.e-]+)', body).group(1))
        name = re.search(r'\n\s+NAME (["\'`])(.*?)\1', body)
        out.append((pos, ln, name.group(2) if name else ''))
    return out


def regions(rpp):
    """(start, end, name) of every region in a saved project."""
    starts, out = {}, []
    for m in re.finditer(r'^\s*MARKER (\d+) ([\d.e-]+) (?:(["\'`])(.*?)\3|(\S*)) (\d+)', rpp, re.M):
        idx, pos, name, flags = int(m.group(1)), float(m.group(2)), m.group(4) if m.group(3) else (m.group(5) or ''), int(m.group(6))
        if not flags & 1:
            continue
        if idx in starts:
            s, n = starts.pop(idx)
            out.append((s, pos, n))
        else:
            starts[idx] = (pos, name)
    return out


def run(reaper, work, rpp_path, screenplay, timing, snap):
    log = os.path.join(work, f'log-{timing}.txt')
    env = dict(os.environ, SR_ROOT=ROOT, SR_SCRIPT=screenplay, SR_TIMING=timing, SR_SNAP=snap, SR_LOG=log)
    subprocess.run([reaper, '-newinst', '-nosplash', rpp_path, os.path.join(ROOT, 'tests', 'smoke.lua')], env=env, timeout=900)
    text = open(log, encoding='utf-8').read() if os.path.exists(log) else ''
    print(f'--- {timing} ---')
    print(text.strip())
    return open(rpp_path, encoding='utf-8').read()


def check(rpp, label):
    its, rgs = items(rpp), regions(rpp)
    named = [(p, l, n) for p, l, n in its if re.match(r'\d+ ', n)]
    bad = 0
    for p, l, n in named:
        # A region for this line that mostly sits on this item (items can be
        # padded past the words, and bar-snapped regions run past the item).
        num = n.split(' ')[0]
        ok = any(r[2].startswith(num + ' ') and min(r[1], p + l) - max(r[0], p) >= 0.5 * min(r[1] - r[0], l) for r in rgs)
        if not ok:
            bad += 1
            if bad <= 10:
                print(f'  no region for item "{n}" at {p:.2f}')
    print(f'{label}: {len(rgs)} regions, {len(its)} items, {len(named) - bad}/{len(named)} named items covered by their line')
    return bad == 0 and len(rgs) > 0


def main():
    args = sys.argv[1:]
    if len(args) < 2:
        sys.exit(__doc__)
    rpp_in, screenplay = os.path.abspath(args[0]), os.path.abspath(args[1])
    tempo = args[args.index('--tempo') + 1] if '--tempo' in args else None
    reaper = args[args.index('--reaper') + 1] if '--reaper' in args else r'C:\Program Files\REAPER (x64)\reaper.exe'
    helper = os.path.join(ROOT, 'target', 'quick', 'script-regions.exe')
    shutil.copy(helper, os.path.join(ROOT, 'reaper', 'script-regions.exe'))

    work = tempfile.mkdtemp(prefix='script-regions-smoke-')
    try:
        text = absolutize(open(rpp_in, encoding='utf-8').read(), os.path.dirname(rpp_in))
        if tempo:
            text = re.sub(r'TEMPO [\d.]+', f'TEMPO {tempo}', text, count=1)
        rpp = os.path.join(work, 'smoke.rpp')
        open(rpp, 'w', encoding='utf-8').write(text)

        ok = check(run(reaper, work, rpp, screenplay, 'seconds', 'beat'), 'seconds')
        after = run(reaper, work, rpp, screenplay, 'beats', 'bar')
        ok = check(after, 'beats/bar') and ok
        # Every region edge should sit on a bar line now.
        bpm = float(re.search(r'TEMPO ([\d.]+) (\d+)', after).group(1))
        num = int(re.search(r'TEMPO [\d.]+ (\d+)', after).group(1))
        bar = 60.0 / bpm * num
        off = [abs(x / bar - round(x / bar)) for s, e, _ in regions(after) for x in (s, e)]
        worst = max(off) if off else 0
        print(f'bar alignment: worst edge {worst * bar * 1000:.2f} ms off a bar line')
        ok = ok and worst * bar < 0.001
        print('PASS' if ok else 'FAIL')
        sys.exit(0 if ok else 1)
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == '__main__':
    main()
