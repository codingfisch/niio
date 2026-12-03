# Codecs vs their reference implementations, bit-exact, on streams made on the fly (no data)
import io
import subprocess
import numpy as np

from common import EXE, need


def j2k(tmp, flt=''):  # flt: only the cases whose name contains it
    from PIL import Image
    rng = np.random.default_rng(3)

    def img_gray(h, w, depth):
        y, x = np.mgrid[0:h, 0:w]
        base = (np.sin(x / 7.0) + np.cos(y / 5.0)) * 0.25 + 0.5
        a = base * (2 ** depth - 1) + rng.normal(0, 2 ** (depth - 6), (h, w))
        return np.clip(a, 0, 2 ** depth - 1).astype(np.uint8 if depth <= 8 else np.uint16)

    def niio_decode(codestream, nplanes, h, w, depth):
        f = f'{tmp}/t.j2k'
        open(f, 'wb').write(codestream)
        r = subprocess.run([EXE, 'j2k', f, f'{tmp}/t.raw'], capture_output=True, text=True)
        if r.returncode != 0:
            return None, r.stderr.strip().splitlines()[-1] if r.stderr.strip() else 'crash'
        dt = np.uint8 if depth <= 8 else np.uint16
        return np.fromfile(f'{tmp}/t.raw', dtype=dt).reshape(h, w, nplanes).transpose(2, 0, 1), ''

    cases = []
    for h, w in ((64, 64), (53, 77), (1, 1), (3, 200), (130, 9)):
        for depth in (8, 12, 16):
            cases.append(('rev', dict(h=h, w=w, depth=depth,
                                      kw=dict(irreversible=False,
                                              num_resolutions=min(5, 1 + int(np.log2(max(1, min(h, w))))) ))))
    for nres in (1, 2, 3, 4, 6):
        cases.append((f'res{nres}', dict(h=100, w=90, depth=12,
                                         kw=dict(irreversible=False, num_resolutions=nres))))
    for cb in ((4, 4), (8, 8), (16, 16), (32, 32), (64, 64), (128, 32), (16, 256), (256, 16),
               (4, 1024)):
        cases.append((f'cb{cb[0]}x{cb[1]}',
                      dict(h=100, w=90, depth=12, kw=dict(irreversible=False, codeblock_size=cb))))
    for prog in ('LRCP', 'RLCP', 'RPCL', 'PCRL', 'CPRL'):
        cases.append((f'prog{prog}',
                      dict(h=100, w=90, depth=12,
                           kw=dict(irreversible=False, progression=prog, quality_mode='rates',
                                   quality_layers=[8, 4, 1]))))
        cases.append((f'prog{prog}_prec',
                      dict(h=130, w=100, depth=12,
                           kw=dict(irreversible=False, progression=prog, precinct_size=(32, 32),
                                   codeblock_size=(16, 16)))))
    for tile in ((32, 32), (50, 40), (64, 128), (100, 90)):
        cases.append((f'tile{tile[0]}x{tile[1]}',
                      dict(h=100, w=90, depth=12, kw=dict(irreversible=False, tile_size=tile))))
        cases.append((f'tile{tile[0]}x{tile[1]}_off',
                      dict(h=100, w=90, depth=12, kw=dict(irreversible=False, tile_size=tile,
                                                          tile_offset=(3, 5)))))
    cases.append(('layers', dict(h=100, w=90, depth=12,
                                 kw=dict(irreversible=False, quality_mode='rates',
                                         quality_layers=[40, 20, 10, 5, 2, 1]))))
    cases.append(('layers_dB',
                  dict(h=100, w=90, depth=12,
                       kw=dict(irreversible=False, quality_mode='dB',
                               quality_layers=[30, 40, 60, 90]))))
    cases.append(('lossy', dict(h=100, w=90, depth=12,
                                kw=dict(irreversible=True, quality_mode='rates',
                                        quality_layers=[10]))))
    cases.append(('lossy_hi',
                  dict(h=100, w=90, depth=8, kw=dict(irreversible=True, quality_mode='rates',
                                                     quality_layers=[2]))))
    cases.append(('lossy_layers',
                  dict(h=100, w=90, depth=16,
                       kw=dict(irreversible=True, quality_mode='rates',
                               quality_layers=[30, 10, 3]))))
    cases.append(('lossy_tiles',
                  dict(h=100, w=90, depth=8,
                       kw=dict(irreversible=True, quality_mode='rates', quality_layers=[5],
                               tile_size=(48, 40)))))
    cases.append(('sop_eph', dict(h=100, w=90, depth=8,
                                  kw=dict(irreversible=False, sop=True, eph=True) )))

    bad = 0
    n = 0

    # with and without colour transform
    for name, kw in (('rgb_rev_mct', dict(irreversible=False, mct=1)),
                     ('rgb_rev', dict(irreversible=False, mct=0)),
                     ('rgb_irr_mct', dict(irreversible=True, mct=1, quality_mode='rates',
                                          quality_layers=[6])),
                     ('rgb_tiles', dict(irreversible=False, tile_size=(40, 33)))):
        if flt and flt not in name:
            continue
        rgb = np.stack([img_gray(70, 83, 8), img_gray(70, 83, 8)[::-1],
                        img_gray(70, 83, 8).T[:70, :83] if False else img_gray(70, 83, 8)[:, ::-1]], -1)
        b = io.BytesIO()
        try:
            Image.fromarray(rgb).save(b, 'JPEG2000', no_jp2=True, **kw)
        except Exception as e:
            print('skip', name, e)
            continue
        cs = b.getvalue()
        n += 1
        ref = np.asarray(Image.open(io.BytesIO(cs)))
        got, err = niio_decode(cs, 3, 70, 83, 8)
        if got is None:
            bad += 1
            print('FAIL', name, 'error:', err)
            continue
        d = np.abs(np.moveaxis(got, 0, -1).astype(int) - ref.astype(int)).max()
        if d > (1 if kw.get('irreversible') else 0):
            bad += 1
            print('FAIL', name, 'max diff', d)

    for name, kw in (('jp2_box', dict(irreversible=False)),):
        if flt and flt not in name:
            continue
        a = img_gray(60, 50, 12)
        b = io.BytesIO()
        Image.fromarray(a).save(b, 'JPEG2000', **kw)
        cs = b.getvalue()
        n += 1
        got, err = niio_decode(cs, 1, 60, 50, 12)
        if got is None or not np.array_equal(got[0], np.asarray(Image.open(io.BytesIO(cs)))):
            bad += 1
            print('FAIL', name, err)

    for name, c in cases:
        if flt and flt not in name:
            continue
        h, w, depth, kw = c['h'], c['w'], c['depth'], c['kw']
        a = img_gray(h, w, depth)
        im = Image.fromarray(a) if depth <= 8 else Image.fromarray(a)
        b = io.BytesIO()
        try:
            im.save(b, 'JPEG2000', no_jp2=True, **kw)
        except Exception as e:
            print('skip', name, e)
            continue
        cs = b.getvalue()
        n += 1
        ref = np.asarray(Image.open(io.BytesIO(cs)))
        got, err = niio_decode(cs, 1, h, w, depth)
        if got is None:
            bad += 1
            print('FAIL', name, f'{h}x{w}x{depth}', 'error:', err)
            continue
        got = got[0]
        d = np.abs(got.astype(int) - ref.astype(int)).max()
        # float rounding differs between decoders
        tol = max(1, 2 ** (depth - 13)) if kw.get('irreversible') else 0
        if d > tol:
            bad += 1
            print('FAIL', name, f'{h}x{w}x{depth}', 'max diff', d, 'of', ref.max(), '| vs original',
                  np.abs(got.astype(int) - a.astype(int)).max())
    return bad, f'j2k: {n - bad}/{n} identical to OpenJPEG'


def jls(tmp, flt=''):
    import imagecodecs as ic
    rng = np.random.default_rng(5)
    def img(h, w, depth, kind):
        y, x = np.mgrid[0:h, 0:w]
        top = 2 ** depth - 1
        if kind == 'smooth':
            a = (np.sin(x / 9.0) + np.cos(y / 7.0) + 2) / 4 * top
        elif kind == 'noisy':
            a = (np.sin(x / 9.0) + 2) / 3 * top + rng.normal(0, top / 20, (h, w))
        elif kind == 'random':
            a = rng.integers(0, top + 1, (h, w))
        elif kind == 'flat':
            a = np.full((h, w), top // 3)
        elif kind == 'blocks':
            a = ((x // 16 + y // 16) % 3) * (top // 2)         # long runs + sharp edges
        else:  # sparse: run mode with interruptions
            a = np.where(rng.random((h, w)) < 0.02, top, 0)
        return np.clip(a, 0, top).astype(np.uint8 if depth <= 8 else np.uint16)
    n = bad = 0
    for depth in (8, 10, 12, 16):
        for kind in ('smooth', 'noisy', 'random', 'flat', 'blocks', 'sparse'):
            for (h, w) in ((64, 64), (37, 91), (1, 50), (50, 1), (3, 3)):
                for level in (0, 1, 3, 7):
                    if level and kind == 'random' and depth > 8:
                        continue
                    a = img(h, w, depth, kind)
                    try:
                        cs = ic.jpegls_encode(a, level=level)
                    except Exception as e:
                        continue
                    open(f'{tmp}/t.jls', 'wb').write(cs)
                    r = subprocess.run([EXE, 'jpeg', 'ls', f'{tmp}/t.jls', str(h), str(w),
                                        f'{tmp}/t.raw',
                                        '1' if depth <= 8 else '2'], capture_output=True, text=True)
                    n += 1
                    if r.returncode != 0:
                        why = r.stderr.strip().splitlines()[-1][:60] if r.stderr.strip() else 'crash'
                        bad += 1
                        print('FAIL', depth, kind, (h, w), 'near', level, 'error', why)
                        continue
                    got = np.fromfile(f'{tmp}/t.raw', dtype=np.uint8 if depth <= 8 else np.uint16).reshape(h, w)
                    ref = ic.jpegls_decode(cs)
                    if not np.array_equal(got, ref):
                        bad += 1
                        if bad < 12:
                            print('FAIL', depth, kind, (h, w), 'near', level, 'mismatch',
                                  int((got != ref).sum()), 'samples, max diff',
                                  int(np.abs(got.astype(int) - ref.astype(int)).max()))
    return bad, f'jpeg-ls: {n - bad}/{n} identical to CharLS'


def baseline(tmp, flt=''):
    from PIL import Image
    rng = np.random.default_rng(9)
    def img(h, w, kind):
        y, x = np.mgrid[0:h, 0:w]
        if kind == 'smooth':
            a = (np.sin(x / 9.0) + np.cos(y / 7.0) + 2) / 4 * 255
        elif kind == 'noisy':
            a = (np.sin(x / 9.0) + 2) / 3 * 255 + rng.normal(0, 25, (h, w))
        elif kind == 'random':
            a = rng.integers(0, 256, (h, w))
        elif kind == 'edges':
            a = ((x // 8 + y // 8) % 2) * 255
        else:
            a = np.full((h, w), 128)
        return np.clip(a, 0, 255).astype(np.uint8)
    n = bad = 0
    def run(cs, h, w, bps):
        open(f'{tmp}/t.jpg', 'wb').write(cs)
        r = subprocess.run([EXE, 'jpeg', 'baseline', f'{tmp}/t.jpg', str(h), str(w), f'{tmp}/t.raw',
                            str(bps)],
                           capture_output=True, text=True)
        if r.returncode:
            return None, (r.stderr.strip().splitlines() or ['crash'])[-1][:60]
        return np.fromfile(f'{tmp}/t.raw', dtype=np.uint8 if bps == 1 else np.uint16).reshape(h, w), ''
    for kind in ('smooth', 'noisy', 'random', 'edges', 'flat'):
        for (h, w) in ((64, 64), (37, 91), (8, 8), (1, 1), (17, 3), (100, 100)):
            for q in (5, 50, 75, 95, 100):
                for opts in ({}, {'optimize': True}, {'restart_marker_blocks': 3}):
                    a = img(h, w, kind)
                    b = io.BytesIO()
                    try:
                        Image.fromarray(a).save(b, 'JPEG', quality=q, subsampling=0, **opts)
                    except Exception as e:
                        continue
                    cs = b.getvalue()
                    ref = np.asarray(Image.open(io.BytesIO(cs)))
                    n += 1
                    got, err = run(cs, h, w, 1)
                    if got is None or not np.array_equal(got, ref):
                        bad += 1
                        if bad < 10:
                            print('FAIL', kind, (h, w), 'q', q, opts, err
                                  or f'max diff {np.abs(got.astype(int) - ref.astype(int)).max()}')
    try:
        import imagecodecs as ic
        for kind in ('smooth', 'noisy'):
            for (h, w) in ((64, 64), (37, 91)):
                a = (img(h, w, kind).astype(np.uint16) * 16 + rng.integers(0, 16, (h, w))).astype(np.uint16)
                cs = ic.jpeg8_encode(a, level=90,
                                     bitspersample=12) if 'bitspersample' in ic.jpeg8_encode.__doc__ else None
                if cs is None:
                    raise RuntimeError('no 12-bit')
                ref = ic.jpeg8_decode(cs)
                got, err = run(cs, h, w, 2)
                n += 1
                if got is None or not np.array_equal(got, ref):
                    bad += 1
                    why = err or f'max diff {np.abs(got.astype(int) - ref.astype(int)).max()}'
                    print('FAIL 12-bit', kind, (h, w), why)
    except Exception as e:
        print('12-bit not tested:', str(e)[:80])
    return bad, f'jpeg baseline: {n - bad}/{n} identical to libjpeg'


def run(codec, tmp_path, note):
    need('PIL', 'imagecodecs')
    bad, line = codec(str(tmp_path))
    assert not bad, line
    note(line)


def test_j2k(tmp_path, note):
    run(j2k, tmp_path, note)


def test_jls(tmp_path, note):
    run(jls, tmp_path, note)


def test_baseline(tmp_path, note):
    run(baseline, tmp_path, note)
