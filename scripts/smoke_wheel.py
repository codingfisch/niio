# python scripts/smoke_wheel.py, against an INSTALLED wheel (needs only numpy)
import os
import tempfile
import numpy as np

import niio
assert 'bindings' not in niio.__file__, f'testing the source tree, not a wheel: {niio.__file__}'
assert niio.__version__[0].isdigit() and '+' not in niio.__version__, niio.__version__
a = (np.arange(24 * 20 * 10) % 1000).astype(np.int16).reshape(24, 20, 10, order='F')
with tempfile.TemporaryDirectory() as d:
    for ext in ('.nii', '.nii.gz', '.nii.zst'):
        niio.save(f'{d}/x{ext}', a, spacing=(1.5, 1.5, 2.0))
        v = niio.load(f'{d}/x{ext}')
        assert np.array_equal(v.array, a) and np.allclose(v.spacing, (1.5, 1.5, 2.0)), ext
        assert np.allclose(np.diag(v.affine)[:3], (1.5, 1.5, 2.0)), ext
print(f'wheel smoke test ok; niio {niio.__version__}, lib: {os.path.basename(niio._lib._name)}')
