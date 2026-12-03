# The Python blocks of README.md and the browser demo (bindings/js/demo.html), run as a user would run them
import os
import re
import shutil
import pytest
import functools
import threading
import subprocess
import http.server
import numpy as np

from common import dataset, import_niio, missing, need, ROOT


def readme_blocks(dicom):
    text = open(os.path.join(ROOT, 'README.md'), encoding='utf-8').read()
    return [block for block in re.findall(r'```python\n(.*?)```', text, re.S) if ('load_dicom' in block) == dicom]


def run(blocks):
    namespace = {'niio': import_niio()}  # for the DICOM block, which has no import
    for block in blocks:
        exec(block, namespace)
    return f'{len(blocks)} README blocks run'


def test_readme_nifti(nifti, tmp_path, monkeypatch, note):
    shutil.copy(f'{nifti}/i16_rot.nii.gz', tmp_path / 'brain.nii.gz')
    monkeypatch.chdir(tmp_path)
    note(run(readme_blocks(dicom=False)))


@pytest.mark.data
def test_readme_dicom(tmp_path, monkeypatch, note):
    shutil.copytree(dataset('dcm_qa_philips'), tmp_path / 'dicom_dir')
    monkeypatch.chdir(tmp_path)
    note(run(readme_blocks(dicom=True)))


def test_browser(nifti, note):
    need('playwright', 'node')
    from playwright.sync_api import sync_playwright, Error
    subprocess.run(['node', os.path.join(ROOT, 'bindings/js/build.mjs'), '--copy-only'],
                   check=True,
                   # zig-out/bin/niio.wasm (made by conftest) -> bindings/js
                   capture_output=True)
    handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=ROOT)
    handler.log_message = lambda *args: None
    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    path = f'{nifti}/i16_rot.nii.gz'
    try:
        with sync_playwright() as playwright:
            try:
                browser = playwright.chromium.launch()
            except Error:
                try:
                    browser = playwright.chromium.launch(channel='chrome')
                except Error:
                    pytest.skip('no browser for playwright (`playwright install chromium`)')
            page = browser.new_page()
            errors = []
            page.on('pageerror', lambda error: errors.append(str(error)))
            page.goto(f'http://127.0.0.1:{server.server_port}/bindings/js/demo.html')
            page.set_input_files('#file', path)
            page.wait_for_function("document.getElementById('info').textContent", timeout=20000)
            info = page.text_content('#info')
            width, height, pixels = page.evaluate("""() => { const c = document.getElementById('view');
                const d = c.getContext('2d').getImageData(0, 0, c.width, c.height).data;
                return [c.width, c.height, Array.from(d.filter((_, i) => i % 4 == 0))]; }""")
            browser.close()
    finally:
        server.shutdown()
    assert not errors, errors
    array = import_niio().load(path, canonical=True, dtype=np.float32, first_volume=True).array
    axial = array[:, :, array.shape[2] // 2]
    # rows: +y (anterior) up
    ref = (255 * (axial - axial.min()) / (axial.max() - axial.min())).T[::-1]
    got = np.array(pixels, np.float64).reshape(height, width)
    assert (width, height) == axial.shape and np.abs(got - ref).max() <= 1, info
    note(f'browser: {info}')
