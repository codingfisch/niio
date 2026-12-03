# Builds libniio with zig and packs it into the wheel; $NIIO_ZIG overrides the zig on PATH.
# Cross builds (build_wheels.py) set NIIO_ZIG_TARGET and NIIO_WHEEL_PLAT. Editable installs
# only build into zig-out/lib, where __init__.py finds it
import os
import shutil
import tempfile
import sysconfig
import subprocess
from pathlib import Path
from hatchling.builders.hooks.plugin.interface import BuildHookInterface

LIBS = ('libniio.so', 'libniio.dylib', 'niio.dll')


class ZigLibHook(BuildHookInterface):
    PLUGIN_NAME = 'custom'

    def initialize(self, version, build_data):
        if self.target_name != 'wheel':
            return
        root, target = Path(self.root), os.environ.get('NIIO_ZIG_TARGET')
        zig = os.environ.get('NIIO_ZIG') or shutil.which('zig')
        if not zig:
            raise RuntimeError('niio needs Zig 0.17.1 on PATH (or $NIIO_ZIG) to build libniio')
        self.tmp = tempfile.mkdtemp(prefix='niio-lib-') if target else None
        prefix = Path(self.tmp) if target else root / 'zig-out'
        cmd = [zig, 'build', 'lib', '-Doptimize=ReleaseFast', '--prefix', str(prefix)]
        subprocess.run(cmd + ([f'-Dtarget={target}'] if target else []), cwd=root, check=True)
        if version == 'editable':
            return
        # dll: bin/
        lib = next((f for sub in ('lib', 'bin') for n in LIBS if (f := prefix / sub / n).exists()),
                   None)
        if lib is None:
            raise RuntimeError(f'zig build lib made none of {LIBS} under {prefix}')
        plat = os.environ.get('NIIO_WHEEL_PLAT') or sysconfig.get_platform().replace('-', '_').replace('.', '_')
        build_data['force_include'][str(lib)] = f'niio/{lib.name}'
        build_data['pure_python'], build_data['tag'] = False, f'py3-none-{plat}'

    def finalize(self, version, build_data, artifact_path):
        if getattr(self, 'tmp', None):
            shutil.rmtree(self.tmp, ignore_errors=True)
