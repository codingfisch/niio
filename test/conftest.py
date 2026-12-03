# tiers: default (no data), --data DIR (DICOM, one set per vendor), --full, --external (others' data)
import os
import time
import uuid
import pytest
import shutil
import subprocess
from pathlib import Path

import common

TIERS = {'data': '--data', 'full': '--full', 'external': '--external'}
RESULTS = {}    # nodeid -> (outcome, note, seconds)
# nodeid -> seconds (setup + call), kept in the pytest cache for the next run's order
DURATIONS = {}


def pytest_addoption(parser):
    parser.addoption('--data', type=Path, metavar='DIR',
                     help='test data (test/data/fetch_data.py DIR): adds the DICOM checks on the quick sets')
    parser.addoption('--full', action='store_true',
                     help='every DICOM check on every set in --data DIR')
    parser.addoption('--external', action='store_true',
                     help='public sets (and test/private issue data) in --data DIR (fetch_data.py --tier all)')
    parser.addoption('--zig', default=shutil.which('zig') or 'zig', help='zig binary for the build')
    parser.addoption('--fail-on-skip', action='store_true',
                     help='exit 1 if any test was skipped (CI)')


def pytest_configure(config):
    for tier, opt in TIERS.items():
        config.addinivalue_line('markers', f'{tier}: runs with {opt} only')
    data = config.getoption('--data')
    if data and not str(config.rootpath).startswith(os.path.realpath(common.ROOT)):
        # else pytest takes DIR in `--data DIR` as test path
        raise pytest.UsageError(f'write --data={data} (with "=")')
    if (config.getoption('--full') or config.getoption('--external')) and not data:
        raise pytest.UsageError('--full / --external need --data DIR')
    common.DATA = str(data.resolve()) if data else None
    common.WORK = os.path.join(common.DATA or os.path.join(common.ROOT, 'test', 'data'), 'work')
    # xdist workers inherit it (common.once)
    os.environ.setdefault('NIIO_TEST_RUN', uuid.uuid4().hex)
    if n := int(os.environ.get('PYTEST_XDIST_WORKER_COUNT', 0)):
        os.environ.setdefault('NIIO_THREADS', str(max(1, (os.cpu_count() or 1) // n)))


def controller(config):
    return not hasattr(config, 'workerinput')


@pytest.hookimpl(tryfirst=True)  # before xdist starts its workers, which inherit NIIO_TEST_BUILD
def pytest_sessionstart(session):
    if not controller(session.config) or session.config.option.collectonly:
        return
    zig, t0 = session.config.getoption('--zig'), time.time()
    if not shutil.which(zig):
        pytest.exit(f'no zig ({zig}); --zig PATH', returncode=1)
    for cmd in ([zig, 'build', '-Doptimize=ReleaseFast'], [zig, 'build', 'wasm']):
        r = subprocess.run(cmd, cwd=common.ROOT, capture_output=True, text=True)
        if r.returncode:
            pytest.exit(f'{" ".join(cmd[1:])} failed:\n{r.stderr[-3000:]}', returncode=1)
    os.environ['NIIO_TEST_BUILD'] = f'{time.time() - t0:.1f}'


def pytest_collection_modifyitems(config, items):
    keep, drop = [], []
    for item in items:
        off = [t for t in TIERS if item.get_closest_marker(t) and not config.getoption(TIERS[t])]
        (drop if off else keep).append(item)
    known = config.cache.get('niio/durations', {})
    keep.sort(key=lambda it: -known.get(it.nodeid, 1e9))  # longest first, unknown ones before them
    config.hook.pytest_deselected(items=drop)
    items[:] = keep


@pytest.fixture
def note(request):
    # shown for the test in the `checks` summary
    return lambda text: request.node.user_properties.append(('note', str(text)))


@pytest.fixture(scope='session')
def nifti():
    common.need(*common.FIXTURE_DEPS)
    return common.once(os.path.join(common.WORK, 'nifti'), common.make_nifti_fixtures)


def pytest_runtest_logreport(report):
    DURATIONS[report.nodeid] = DURATIONS.get(report.nodeid, 0) + report.duration
    old = RESULTS.get(report.nodeid)
    if report.skipped:
        text = report.longrepr[2].removeprefix('Skipped: ')
    elif report.failed:
        text = (getattr(getattr(report.longrepr, 'reprcrash', None), 'message', None)
                or str(report.longrepr)).splitlines()[0][:200]
    else:
        text = next((v for k, v in report.user_properties if k == 'note'), '')
    if old and old[0] != 'passed':
        RESULTS[report.nodeid] = (*old[:2], DURATIONS[report.nodeid])  # first problem kept
    elif report.outcome != 'passed' or report.when == 'call':
        RESULTS[report.nodeid] = (report.outcome, text, DURATIONS[report.nodeid])


def pytest_terminal_summary(terminalreporter, config):
    if not controller(config) or not RESULTS:
        return
    terminalreporter.section('checks')
    for nodeid, (outcome, text, secs) in sorted(RESULTS.items()):
        terminalreporter.write_line(f'{outcome.upper()[:4]:4}  {nodeid}   {text}   ({secs:.1f}s)')


def pytest_sessionfinish(session, exitstatus):
    if not controller(session.config):
        return
    if DURATIONS:
        session.config.cache.set('niio/durations',
                                 session.config.cache.get('niio/durations', {})
                                 | {k: round(v, 2) for k, v in DURATIONS.items()})
    skips = [k for k, v in RESULTS.items() if v[0] == 'skipped']
    if session.config.getoption('--fail-on-skip') and skips and exitstatus == 0:
        session.exitstatus = 1
