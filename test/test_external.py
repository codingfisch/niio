# --external: niio vs dcm2niix / nibabel on data we did not make (fetch_data.py DIR --tier all).
#   python test/test_external.py DIR [--set issues|public|all] [--only GLOB] [--jobs N] [--timeout S]
#                                    [--write README]
import os
import re
import sys
import json
import time
import pytest
import shutil
import fnmatch
import argparse
import tempfile
import subprocess
import numpy as np
from collections import Counter
from concurrent.futures import ThreadPoolExecutor

import common
from common import EXE
HERE = os.path.dirname(os.path.abspath(__file__))

# case ids: issues "<issue>/<dir>", public "<repo>/<file>"
# cases that must come out 'identical' (regression guard; all identical on 2026-11-11)
MUST_MATCH = {
    'dicom-test-files/data/WG04/JLSN/CT2_JLSN',
    'dicom-test-files/data/WG04/JLSN/MR3_JLSN',
    'dicom-test-files/data/WG04/JLSN/MR4_JLSN',
    'dicom-test-files/data/WG04/RLE/CT1_RLE',
    'dicom-test-files/data/WG04/RLE/CT2_RLE',
    'dicom-test-files/data/WG04/RLE/MR1_RLE',
    'dicom-test-files/data/WG04/RLE/MR2_RLE',
    'dicom-test-files/data/WG04/RLE/MR3_RLE',
    'dicom-test-files/data/WG04/RLE/MR4_RLE',
    'dicom-test-files/data/pydicom/693_J2KI.dcm',
    'dicom-test-files/data/pydicom/693_J2KR.dcm',
    'dicom-test-files/data/pydicom/693_UNCI.dcm',
    'dicom-test-files/data/pydicom/693_UNCR.dcm',
    'dicom-test-files/data/pydicom/CT_small.dcm',
    'dicom-test-files/data/pydicom/MR2_UNCI.dcm',
    'dicom-test-files/data/pydicom/MR2_UNCR.dcm',
    'dicom-test-files/data/pydicom/MR_small.dcm',
    'dicom-test-files/data/pydicom/MR_small_RLE.dcm',
    'dicom-test-files/data/pydicom/MR_small_bigendian.dcm',
    'dicom-test-files/data/pydicom/MR_small_expb.dcm',
    'dicom-test-files/data/pydicom/MR_small_implicit.dcm',
    'dicom-test-files/data/pydicom/MR_small_jp2klossless.dcm',
    'dicom-test-files/data/pydicom/MR_small_jpeg_ls_lossless.dcm',
    'dicom-test-files/data/pydicom/MR_small_padded.dcm',
    'dicom-test-files/data/pydicom/badVR.dcm',
    'dicom-test-files/data/pydicom/bad_sequence.dcm',
    'dicom-test-files/data/pydicom/eCT_Supplemental.dcm',
    'dicom-test-files/data/pydicom/explicit_VR-UN.dcm',
    'dicom-test-files/data/pydicom/liver.dcm',
    'dicom-test-files/data/pydicom/liver_1frame.dcm',
    'dicom-test-files/data/pydicom/liver_expb.dcm',
    'dicom-test-files/data/pydicom/liver_expb_1frame.dcm',
    'dicom-test-files/data/pydicom/rtdose.dcm',
    'dicom-test-files/data/pydicom/rtdose_1frame.dcm',
    'dicom-test-files/data/pydicom/rtdose_expb.dcm',
    'dicom-test-files/data/pydicom/rtdose_expb_1frame.dcm',
    'dicom-test-files/data/pydicom/rtdose_rle_1frame.dcm',
    'nibabel/doc/source/downloads/someones_anatomy.nii.gz',
    'nibabel/doc/source/downloads/someones_epi.nii.gz',
    'nibabel/nibabel/nicom/tests/data/4d_multiframe_test.dcm',
    'nibabel/nibabel/nicom/tests/data/decimal_rescale.dcm',
    'nibabel/nibabel/tests/data/anatomical.nii',
    'nibabel/nibabel/tests/data/example4d.nii.gz',
    'nibabel/nibabel/tests/data/example_nifti2.nii.gz',
    'nibabel/nibabel/tests/data/functional.nii',
    'nibabel/nibabel/tests/data/reoriented_anat_moved.nii',
    'nibabel/nibabel/tests/data/resampled_anat_moved.nii',
    'nibabel/nibabel/tests/data/standard.nii.gz',
    'niimath_tests/Canonical/AILroi.nii.gz',
    'niimath_tests/Canonical/AIRroi.nii.gz',
    'niimath_tests/Canonical/ALIroi.nii.gz',
    'niimath_tests/Canonical/ALSroi.nii.gz',
    'niimath_tests/Canonical/ARIroi.nii.gz',
    'niimath_tests/Canonical/ARSroi.nii.gz',
    'niimath_tests/Canonical/ASLroi.nii.gz',
    'niimath_tests/Canonical/ASRroi.nii.gz',
    'niimath_tests/Canonical/IALroi.nii.gz',
    'niimath_tests/Canonical/IARroi.nii.gz',
    'niimath_tests/Canonical/ILAroi.nii.gz',
    'niimath_tests/Canonical/ILProi.nii.gz',
    'niimath_tests/Canonical/IPLroi.nii.gz',
    'niimath_tests/Canonical/IPRroi.nii.gz',
    'niimath_tests/Canonical/IRAroi.nii.gz',
    'niimath_tests/Canonical/IRProi.nii.gz',
    'niimath_tests/Canonical/LAIroi.nii.gz',
    'niimath_tests/Canonical/LASroi.nii.gz',
    'niimath_tests/Canonical/LIAroi.nii.gz',
    'niimath_tests/Canonical/LIProi.nii.gz',
    'niimath_tests/Canonical/LPIroi.nii.gz',
    'niimath_tests/Canonical/LPSroi.nii.gz',
    'niimath_tests/Canonical/LSAroi.nii.gz',
    'niimath_tests/Canonical/LSProi.nii.gz',
    'niimath_tests/Canonical/PILroi.nii.gz',
    'niimath_tests/Canonical/PIRroi.nii.gz',
    'niimath_tests/Canonical/PLIroi.nii.gz',
    'niimath_tests/Canonical/PLSroi.nii.gz',
    'niimath_tests/Canonical/PRIroi.nii.gz',
    'niimath_tests/Canonical/PRSroi.nii.gz',
    'niimath_tests/Canonical/PSLroi.nii.gz',
    'niimath_tests/Canonical/PSRroi.nii.gz',
    'niimath_tests/Canonical/RAIroi.nii.gz',
    'niimath_tests/Canonical/RASroi.nii.gz',
    'niimath_tests/Canonical/RIAroi.nii.gz',
    'niimath_tests/Canonical/RIProi.nii.gz',
    'niimath_tests/Canonical/RPIroi.nii.gz',
    'niimath_tests/Canonical/RPSroi.nii.gz',
    'niimath_tests/Canonical/RSAroi.nii.gz',
    'niimath_tests/Canonical/RSProi.nii.gz',
    'niimath_tests/Canonical/SALroi.nii.gz',
    'niimath_tests/Canonical/SARroi.nii.gz',
    'niimath_tests/Canonical/SLAroi.nii.gz',
    'niimath_tests/Canonical/SLProi.nii.gz',
    'niimath_tests/Canonical/SPLroi.nii.gz',
    'niimath_tests/Canonical/SPRroi.nii.gz',
    'niimath_tests/Canonical/SRAroi.nii.gz',
    'niimath_tests/Canonical/SRProi.nii.gz',
    'niimath_tests/Canonical/Tar1ReduceEven.nii.gz',
    'niimath_tests/Canonical/TmaxReduceEven.nii.gz',
    'niimath_tests/Canonical/TmaxnReduceEven.nii.gz',
    'niimath_tests/Canonical/TmeanReduceEven.nii.gz',
    'niimath_tests/Canonical/TmedianMedianOdd.nii.gz',
    'niimath_tests/Canonical/TmedianReduceEven.nii.gz',
    'niimath_tests/Canonical/TminReduceEven.nii.gz',
    'niimath_tests/Canonical/TpercBinaryEven.nii.gz',
    'niimath_tests/Canonical/TpercBinaryOdd.nii.gz',
    'niimath_tests/Canonical/TstdReduceEven.nii.gz',
    'niimath_tests/Canonical/XmaxReduceEven.nii.gz',
    'niimath_tests/Canonical/XmaxnReduceEven.nii.gz',
    'niimath_tests/Canonical/XmeanReduceEven.nii.gz',
    'niimath_tests/Canonical/XmedianMedianOdd.nii.gz',
    'niimath_tests/Canonical/XmedianReduceEven.nii.gz',
    'niimath_tests/Canonical/XminReduceEven.nii.gz',
    'niimath_tests/Canonical/XpercBinaryEven.nii.gz',
    'niimath_tests/Canonical/XpercBinaryOdd.nii.gz',
    'niimath_tests/Canonical/XstdReduceEven.nii.gz',
    'niimath_tests/Canonical/YmaxReduceEven.nii.gz',
    'niimath_tests/Canonical/YmaxnReduceEven.nii.gz',
    'niimath_tests/Canonical/YmeanReduceEven.nii.gz',
    'niimath_tests/Canonical/YminReduceEven.nii.gz',
    'niimath_tests/Canonical/YpercBinaryEven.nii.gz',
    'niimath_tests/Canonical/YpercBinaryOdd.nii.gz',
    'niimath_tests/Canonical/YstdReduceEven.nii.gz',
    'niimath_tests/Canonical/ZmaxReduceEven.nii.gz',
    'niimath_tests/Canonical/ZmaxnReduceEven.nii.gz',
    'niimath_tests/Canonical/ZmeanReduceEven.nii.gz',
    'niimath_tests/Canonical/ZmedianMedianOdd.nii.gz',
    'niimath_tests/Canonical/ZmedianReduceEven.nii.gz',
    'niimath_tests/Canonical/ZminReduceEven.nii.gz',
    'niimath_tests/Canonical/ZpercBinaryEven.nii.gz',
    'niimath_tests/Canonical/ZpercBinaryOdd.nii.gz',
    'niimath_tests/Canonical/ZstdReduceEven.nii.gz',
    'niimath_tests/Canonical/absUnary.nii.gz',
    'niimath_tests/Canonical/acosUnary.nii.gz',
    'niimath_tests/Canonical/addBinary2Img.nii.gz',
    'niimath_tests/Canonical/addBinary2ImgRev.nii.gz',
    'niimath_tests/Canonical/addBinaryEven.nii.gz',
    'niimath_tests/Canonical/addBinaryOdd.nii.gz',
    'niimath_tests/Canonical/asinUnary.nii.gz',
    'niimath_tests/Canonical/atanUnary.nii.gz',
    'niimath_tests/Canonical/binUnary.nii.gz',
    'niimath_tests/Canonical/binvUnary.nii.gz',
    'niimath_tests/Canonical/bptfBandPass.nii.gz',
    'niimath_tests/Canonical/bptfHighPass.nii.gz',
    'niimath_tests/Canonical/bptfLowPass.nii.gz',
    'niimath_tests/Canonical/cosUnary.nii.gz',
    'niimath_tests/Canonical/demean.nii.gz',
    'niimath_tests/Canonical/dilDFilter.nii.gz',
    'niimath_tests/Canonical/dilFFilter.nii.gz',
    'niimath_tests/Canonical/dilMFilter.nii.gz',
    'niimath_tests/Canonical/dilallFilter.nii.gz',
    'niimath_tests/Canonical/divBinary2Img.nii.gz',
    'niimath_tests/Canonical/divBinary2ImgRev.nii.gz',
    'niimath_tests/Canonical/divBinaryEven.nii.gz',
    'niimath_tests/Canonical/divBinaryOdd.nii.gz',
    'niimath_tests/Canonical/edgeUnary.nii.gz',
    'niimath_tests/Canonical/eroFFilter.nii.gz',
    'niimath_tests/Canonical/eroFilter.nii.gz',
    'niimath_tests/Canonical/expUnary.nii.gz',
    'niimath_tests/Canonical/fillh26Unary.nii.gz',
    'niimath_tests/Canonical/fillhUnary.nii.gz',
    'niimath_tests/Canonical/fmeanFilter.nii.gz',
    'niimath_tests/Canonical/fmeanuFilter.nii.gz',
    'niimath_tests/Canonical/fmedianFilter.nii.gz',
    'niimath_tests/Canonical/indexUnary.nii.gz',
    'niimath_tests/Canonical/ingBinaryEven.nii.gz',
    'niimath_tests/Canonical/ingBinaryOdd.nii.gz',
    'niimath_tests/Canonical/inmBinaryEven.nii.gz',
    'niimath_tests/Canonical/inmBinaryOdd.nii.gz',
    'niimath_tests/Canonical/logUnary.nii.gz',
    'niimath_tests/Canonical/maxBinary2Img.nii.gz',
    'niimath_tests/Canonical/maxBinary2ImgRev.nii.gz',
    'niimath_tests/Canonical/maxBinaryEven.nii.gz',
    'niimath_tests/Canonical/maxBinaryOdd.nii.gz',
    'niimath_tests/Canonical/minBinary2Img.nii.gz',
    'niimath_tests/Canonical/minBinary2ImgRev.nii.gz',
    'niimath_tests/Canonical/minBinaryEven.nii.gz',
    'niimath_tests/Canonical/minBinaryOdd.nii.gz',
    'niimath_tests/Canonical/mulBinary2Img.nii.gz',
    'niimath_tests/Canonical/mulBinary2ImgRev.nii.gz',
    'niimath_tests/Canonical/mulBinaryEven.nii.gz',
    'niimath_tests/Canonical/mulBinaryOdd.nii.gz',
    'niimath_tests/Canonical/nanUnary.nii.gz',
    'niimath_tests/Canonical/nanmUnary.nii.gz',
    'niimath_tests/Canonical/rank.nii.gz',
    'niimath_tests/Canonical/ranknorm.nii.gz',
    'niimath_tests/Canonical/recipUnary.nii.gz',
    'niimath_tests/Canonical/remBinary2Img.nii.gz',
    'niimath_tests/Canonical/remBinary2ImgRev.nii.gz',
    'niimath_tests/Canonical/remBinaryEven.nii.gz',
    'niimath_tests/Canonical/remBinaryOdd.nii.gz',
    'niimath_tests/Canonical/sinUnary.nii.gz',
    'niimath_tests/Canonical/sqrUnary.nii.gz',
    'niimath_tests/Canonical/sqrtUnary.nii.gz',
    'niimath_tests/Canonical/subBinary2Img.nii.gz',
    'niimath_tests/Canonical/subBinary2ImgRev.nii.gz',
    'niimath_tests/Canonical/subBinaryEven.nii.gz',
    'niimath_tests/Canonical/subBinaryOdd.nii.gz',
    'niimath_tests/Canonical/subsamp2offcFilter.nii.gz',
    'niimath_tests/Canonical/tanUnary.nii.gz',
    'niimath_tests/Canonical/thrBinaryEven.nii.gz',
    'niimath_tests/Canonical/thrBinaryOdd.nii.gz',
    'niimath_tests/Canonical/thrPBinaryPEven.nii.gz',
    'niimath_tests/Canonical/thrpBinaryEven.nii.gz',
    'niimath_tests/Canonical/uthrBinaryEven.nii.gz',
    'niimath_tests/Canonical/uthrBinaryOdd.nii.gz',
    'niimath_tests/Canonical/uthrPBinaryPEven.nii.gz',
    'niimath_tests/Canonical/uthrpBinaryEven.nii.gz',
    'niimath_tests/In/3vols.nii.gz',
    'niimath_tests/In/AIL.nii.gz',
    'niimath_tests/In/AIR.nii.gz',
    'niimath_tests/In/ALI.nii.gz',
    'niimath_tests/In/ALS.nii.gz',
    'niimath_tests/In/ARI.nii.gz',
    'niimath_tests/In/ARS.nii.gz',
    'niimath_tests/In/ASL.nii.gz',
    'niimath_tests/In/ASR.nii.gz',
    'niimath_tests/In/IAL.nii.gz',
    'niimath_tests/In/IAR.nii.gz',
    'niimath_tests/In/ILA.nii.gz',
    'niimath_tests/In/ILP.nii.gz',
    'niimath_tests/In/IPL.nii.gz',
    'niimath_tests/In/IPR.nii.gz',
    'niimath_tests/In/IRA.nii.gz',
    'niimath_tests/In/IRP.nii.gz',
    'niimath_tests/In/LAI.nii.gz',
    'niimath_tests/In/LAS.nii.gz',
    'niimath_tests/In/LAS1.nii.gz',
    'niimath_tests/In/LIA.nii.gz',
    'niimath_tests/In/LIP.nii.gz',
    'niimath_tests/In/LPI.nii.gz',
    'niimath_tests/In/LPS.nii.gz',
    'niimath_tests/In/LSA.nii.gz',
    'niimath_tests/In/LSP.nii.gz',
    'niimath_tests/In/Oldtrick3D.nii.gz',
    'niimath_tests/In/PIL.nii.gz',
    'niimath_tests/In/PIR.nii.gz',
    'niimath_tests/In/PLI.nii.gz',
    'niimath_tests/In/PLS.nii.gz',
    'niimath_tests/In/PRI.nii.gz',
    'niimath_tests/In/PRS.nii.gz',
    'niimath_tests/In/PSL.nii.gz',
    'niimath_tests/In/PSR.nii.gz',
    'niimath_tests/In/RAI.nii.gz',
    'niimath_tests/In/RAS.nii.gz',
    'niimath_tests/In/RAS1.nii.gz',
    'niimath_tests/In/RIA.nii.gz',
    'niimath_tests/In/RIP.nii.gz',
    'niimath_tests/In/RPI.nii.gz',
    'niimath_tests/In/RPS.nii.gz',
    'niimath_tests/In/RSA.nii.gz',
    'niimath_tests/In/RSP.nii.gz',
    'niimath_tests/In/SAL.nii.gz',
    'niimath_tests/In/SAR.nii.gz',
    'niimath_tests/In/SLA.nii.gz',
    'niimath_tests/In/SLP.nii.gz',
    'niimath_tests/In/SPL.nii.gz',
    'niimath_tests/In/SPR.nii.gz',
    'niimath_tests/In/SRA.nii.gz',
    'niimath_tests/In/SRP.nii.gz',
    'niimath_tests/In/bin3D.nii.gz',
    'niimath_tests/In/no_ties.nii.gz',
    'niimath_tests/In/rest4D.nii.gz',
    'niimath_tests/In/stat3D.nii.gz',
    'niimath_tests/In/stat4D.nii.gz',
    'niimath_tests/In/t1.nii.gz',
    'niimath_tests/In/tensorLAS.nii.gz',
    'niimath_tests/In/tensorRAS.nii.gz',
    'niimath_tests/In/tfLAS.nii.gz',
    'niimath_tests/In/tfRAS.nii.gz',
    'niimath_tests/In/trick.nii.gz',
    'niimath_tests/In/trick3D.nii.gz',
    'niimath_tests/In/trickMask.nii.gz',
    'niimath_tests/wasm_benchmark/fixtures/bold_4x4x4x20.nii.gz',
    'niimath_tests/wasm_benchmark/fixtures/dwi_6x6x6x7.nii.gz',
    'niimath_tests/wasm_benchmark/fixtures/dwi_mask.nii.gz',
    'niimath_tests/wasm_benchmark/fixtures/mask_small.nii.gz',
    'niimath_tests/wasm_benchmark/fixtures/mov_small.nii.gz',
    'niimath_tests/wasm_benchmark/fixtures/seg_small.nii.gz',
    'niimath_tests/wasm_benchmark/fixtures/t1_small.nii.gz',
    'niimath_tests/wasm_benchmark/fixtures/t2w_256x256x192_int16.nii.gz',
    'niimath_tests/wasm_benchmark/fixtures/t2w_small_nifti2.nii.gz',
    'niimath_tests/wasm_benchmark/fixtures/tmpl_small.nii.gz',
    'niivue-images/CT_AVM.nii.gz',
    'niivue-images/CT_Abdo.nii.gz',
    'niivue-images/CT_Electrodes.nii.gz',
    'niivue-images/CT_Philips.nii.gz',
    'niivue-images/CT_pitch.nii.gz',
    'niivue-images/Iguana.nii.gz',
    'niivue-images/MR_Gd.nii.gz',
    'niivue-images/chris_MRA.nii.gz',
    'niivue-images/chris_PD.nii.gz',
    'niivue-images/chris_t1.nii.gz',
    'niivue-images/chris_t2.nii.gz',
    'niivue-images/fmri_pitch.nii.gz',
    'niivue-images/mni152.nii.gz',
    'niivue-images/pcasl.nii.gz',
    'niivue-images/spm152.nii.gz',
    'niivue-images/spmMotor.nii.gz',
    'niivue-images/visiblehuman.nii.gz',
    'pydicom-data/data_store/data/693_J2KR.dcm',
    'pydicom-data/data_store/data/693_UNCI.dcm',
    'pydicom-data/data_store/data/693_UNCR.dcm',
    'pydicom-data/data_store/data/MR2_UNCI.dcm',
    'pydicom-data/data_store/data/MR2_UNCR.dcm',
    'pydicom-data/data_store/data/bad_sequence.dcm',
    'pydicom-data/data_store/data/eCT_Supplemental.dcm',
    'pydicom-data/data_store/data/explicit_VR-UN.dcm',
    'pydicom-data/data_store/data/liver.dcm',
    'pydicom-data/data_store/data/liver_expb.dcm',
    'pydicom-data/data_store/data/liver_nonbyte_aligned.dcm',
    'pydicom-data/data_store/data/parametric_map_double_float.dcm',
    'pydicom-data/data_store/data/parametric_map_float.dcm',
}
KNOWN_DIVERGENCE = {  # accepted: investigated, niio right or deliberate
    'dicom-test-files/data/WG04/J2KI/*': 'lossy JPEG 2000 (9/7): within +-1 LSB of OpenJPEG (rounding), the harness '
                                         'compares exactly',
    '*rtdose_rle.dcm': 'multi-frame 32-bit RLE: dcm2niix output is garbage (range -2.1e9..2.1e9), niio equals '
                       'pydicom (795000..1254000)',
    'nibabel/nibabel/*tests/data/[01].dcm': 'synthetic gradient fixtures (36-pixel tiles in a 128 matrix, FOV 65 mm): '
                                            'no ground truth, tile placement differs',
    '*row_major.dconn.nii': 'CIFTI: the NIfTI-2 affine is not spatial',
}
PRIVATE = os.path.join(HERE, 'private', 'external_issues.json')  # issue cases, local only
if os.path.exists(PRIVATE):
    with open(PRIVATE) as f:
        _p = json.load(f)
    MUST_MATCH |= set(_p['must_match'])
    KNOWN_DIVERGENCE |= _p['known_divergence']

SKIP_EXT = ('.zip', '.gz', '.json', '.txt', '.png', '.jpg', '.pdf', '.nii', '.rec', '.par', '.csv',
            '.tsv', '.md', '.bval', '.bvec',
            '.py', '.m', '.log', '.xml', '.html', '.tgz', '.7z', '.mat', '.bz2', '.xz', '.mp4', '.docx', '.xlsx')


def is_dicom(path):
    try:
        if os.path.getsize(path) < 132:
            return False
        with open(path, 'rb') as f:
            h = f.read(132)
        if h[128:132] == b'DICM':
            return True
        if path.lower().endswith(SKIP_EXT) or os.path.getsize(path) > 200_000_000:
            return False
        if h[:2] not in (b'\x08\x00', b'\x02\x00'):
            return False   # non-Part-10 starts with group 0008 (or 0002)
        import pydicom
        ds = pydicom.dcmread(path, force=True, stop_before_pixels=True)
        return 'SOPClassUID' in ds or ('Rows' in ds and 'Modality' in ds)
    except Exception:
        return False


def has_dicom(root):
    for dp, dns, fns in os.walk(root):
        for f in sorted(fns):
            if is_dicom(os.path.join(dp, f)):
                return True
    return False


def discover_issues(datadir, only):
    cases, seen = [], {}  # per sub-folder (recursive) + loose files in <issue>
    for kind in ('attach', 'ext'):
        base = os.path.join(datadir, 'issues', kind)
        if not os.path.isdir(base):
            continue
        for issue in sorted(os.listdir(base), key=lambda s: (not s.isdigit(),
                                                             int(s) if s.isdigit() else 0, s)):
            idir = os.path.join(base, issue)
            if not os.path.isdir(idir):
                continue
            fns = sorted(f for f in os.listdir(idir) if os.path.isfile(os.path.join(idir, f)))
            cand = [(idir, False, f'{issue}', [f for f in fns if is_dicom(os.path.join(idir, f))])]
            for d in sorted(os.listdir(idir)):
                if os.path.isdir(os.path.join(idir, d)):
                    cand.append((os.path.join(idir, d), True, f'{issue}/{d}', None))
            for path, rec, cid, dcm in cand:
                if dcm is None:
                    n = 0
                    sig = []
                    for dp, dns, fs in os.walk(path):
                        dns.sort()
                        for f in sorted(fs):
                            sig.append((os.path.relpath(os.path.join(dp, f), path),
                                        os.path.getsize(os.path.join(dp, f))))
                            if is_dicom(os.path.join(dp, f)):
                                n += 1
                    pars = [os.path.join(dp, f) for dp, _,
                            fs in os.walk(path) for f in fs if f.lower().endswith('.par')]
                else:
                    n = len(dcm)
                    sig = [(f, os.path.getsize(os.path.join(path, f))) for f in fns]
                    pars = [os.path.join(path, f) for f in fns if f.lower().endswith('.par')]
                if n:
                    h = hash((issue, tuple(sig)))
                    if h in seen:
                        continue         # identical files already seen under attach/ or ext/
                    seen[h] = cid
                    cases.append({'id': cid, 'issue': issue, 'dir': path, 'kind': 'dicom', 'n': n,
                                  'rec': rec})
                for p in pars:
                    name = os.path.relpath(p, path) if rec else os.path.basename(p)
                    cases.append({'id': f'{cid}::{name}', 'issue': issue,
                                  'dir': os.path.dirname(p), 'kind': 'parrec', 'n': 1, 'par': os.path.basename(p)})
    if only:
        cases = [c for c in cases if fnmatch.fnmatch(c['id'], only)]
    return cases


def run(cmd, timeout):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, errors='replace', timeout=timeout)
        return r.returncode, r.stdout, r.stderr
    except subprocess.TimeoutExpired:
        return 'timeout', '', ''


def load_canonical(p):  # oblique affine: compare in stored layout
    return common.load_canonical(p, tolerant=True)


def series_num(f):
    return common.series_num(f, -1)


def compare_pair(fa, fb):
    a, aa = load_canonical(fa)
    b, ab = load_canonical(fb)
    if a.ndim == 4 and a.shape[3] == 1:
        a = a[..., 0]
    if b.ndim == 4 and b.shape[3] == 1:
        b = b[..., 0]
    if a.shape != b.shape:
        return 'shape', f'{a.shape} vs {b.shape}'
    if not np.allclose(a.astype(np.float64), b.astype(np.float64), atol=1e-3, rtol=1e-4):
        return 'data', 'voxels differ'
    if not np.allclose(aa, ab, atol=2e-3):
        return 'affine', f'max diff {np.abs(aa - ab).max():.4f}'
    return 'match', ''


SIDE = {'EchoTime': 1e-4, 'RepetitionTime': 1e-4, 'FlipAngle': 1e-4, 'SliceThickness': 1e-4,
        'InversionTime': 1e-4}


def side_diff(fj, gj):
    try:
        r, o = json.load(open(fj)), json.load(open(gj))
    except Exception:
        return []
    bad = []
    for k, tol in SIDE.items():
        if k in r and (k not in o or abs(r[k] - o[k]) > tol * abs(r[k]) + 1e-12):
            bad.append(k)
    for k in ('Modality', 'Manufacturer', 'ProtocolName', 'SeriesDescription'):
        if k in r and o.get(k) != r[k]:
            bad.append(k)
    return bad


def match_any(ref, f, our, our_out):
    # fallback by content: same canonical voxels + affine in any output; dcm2niix *_ADC = 4D + 3D of ours
    try:
        a, aa = load_canonical(f'{ref}/{f}')
        outs = {g: load_canonical(f'{our}/{g}') for g in our_out}
    except Exception as e:
        return 'missing', f'{e}'[:60]
    def ok(b, ab):
        return a.shape == b.shape and np.allclose(a, b, rtol=1e-4, atol=1e-3) and np.allclose(aa, ab, atol=2e-3)
    for g, (b, ab) in outs.items():
        if ok(b, ab):
            return 'match', ''
    if a.ndim == 4:
        for g, (b, ab) in outs.items():
            if b.ndim == 4 and b.shape[:3] == a.shape[:3] and b.shape[3] == a.shape[3] - 1:
                for h, (c3, _) in outs.items():
                    if c3.ndim == 3 and c3.shape == b.shape[:3] and ok(np.concatenate([b, c3[..., None]], 3), ab):
                        return 'match', ''
    return 'missing', ''


def run_case(c, timeout):
    t = tempfile.mkdtemp(prefix='cmp_')
    ref, our = f'{t}/ref', f'{t}/our'
    os.makedirs(ref)
    os.makedirs(our)
    res = {'id': c['id'], 'issue': c['issue'], 'kind': c['kind'], 'n': c['n']}
    try:
        if c['kind'] == 'parrec':
            src = os.path.join(c['dir'], c['par'])
        else:
            src = c['dir']
        rc_r, _, err_r = run(['dcm2niix', '-z', 'n', '-b', 'y', '-ba', 'n', '-d',
                              '9' if c.get('rec') else '0', '-f',
                              '%s_%d', '-o', ref, src], timeout)
        ref_out = sorted(f for f in os.listdir(ref) if f.endswith('.nii')
                         and not re.search(r'_(Tilt|Eq)(_\d+)?\.nii$|_Tilt_Eq', f))
        if c['kind'] == 'parrec':
            res.update(outcome='dcm2niix-only' if ref_out else 'both-fail',
                       reason='PAR/REC: no reader in niio')
            return res
        t0 = time.time()
        rc_o, _, err_o = run([EXE, 'dicom', '-d', '9' if c.get('rec') else '0', c['dir'], our,
                              'nii', '-f', '%s_%d'], timeout)
        res['niio_s'] = round(time.time() - t0, 2)
        crash = rc_o == 'timeout' or (isinstance(rc_o, int)
                                      and rc_o < 0) or re.search(r'panic|Segmentation fault|reached unreachable', err_o)
        our_out = sorted(f for f in os.listdir(our) if f.endswith('.nii'))
        skipped = [l[8:].strip() for l in err_o.splitlines() if l.startswith('skipped')]
        if crash:
            last = (err_o.strip().splitlines() or [''])[-1][:100]
            res.update(outcome='CRASH', reason=('timeout' if rc_o == 'timeout' else f'rc={rc_o}') + ' ' + last)
        elif not ref_out and not our_out:
            res.update(outcome='both-fail',
                       reason=(skipped[0] if skipped else (err_o.strip().splitlines() or [''])[-1])[:120])
        elif not our_out:
            res.update(outcome='dcm2niix-only',
                       reason=(skipped[0] if skipped else (err_o.strip().splitlines() or ['no output'])[-1])[:120])
        elif not ref_out:
            res.update(outcome='niio-only', reason=((err_r.strip().splitlines() or ['no output'])[-1])[:120])
        else:
            ours = {}
            for f in our_out:
                ours.setdefault(series_num(f), []).append(f)
            def mine(f):  # dcm2niix hashes the UID, niio uses 0
                return ours.get(series_num(f)) or (ours.get(0, []) if series_num(f) >= 100000 else [])
            order = ['match', 'affine', 'data', 'shape', 'missing']
            tally = {k: 0 for k in order}
            notes = []
            side = set()
            for f in ref_out:
                best, note, bestg = 'missing', '', None
                # dcm2niix appends the trace/ADC volume; we write it as a separate series
                if f.endswith('_ADC.nii'):
                    try:
                        parts = sorted((load_canonical(f'{our}/{g}')[0] for g in mine(f)),
                                       key=lambda x: -x.ndim)
                        a = load_canonical(f'{ref}/{f}')[0]
                        b = np.concatenate([p if p.ndim == 4 else p[..., None] for p in parts], 3)
                        if a.ndim == 3 and b.shape[3] == 1:
                            b = b[..., 0]
                        ok = b.shape == a.shape and np.allclose(a.astype(float), b.astype(float),
                                                                rtol=1e-4, atol=1e-3)
                        best = 'match' if ok else 'data'
                    except Exception as e:
                        best, note = 'missing', f'ADC {e}'
                else:
                    for g in mine(f):
                        try:
                            r, n = compare_pair(f'{ref}/{f}', f'{our}/{g}')
                        except Exception as e:
                            r, n = 'shape', f'compare error {e}'[:60]
                        if order.index(r) < order.index(best):
                            best, note, bestg = r, n, g
                if best == 'missing':  # dcm2niix renumbers some Philips series
                    best, note = match_any(ref, f, our, our_out)
                tally[best] += 1
                if best != 'match':
                    notes.append(f'{f[:-4]}: {best} {note}'.strip())
                elif bestg:
                    side.update(side_diff(f'{ref}/{f[:-4]}.json', f'{our}/{bestg[:-4]}.json'))
            extra = max(0, len(our_out) - sum(tally[k] for k in ('match', 'affine', 'data',
                                                                 'shape')))
            if all(v == 0 for k, v in tally.items() if k != 'match'):
                res.update(outcome='identical',
                           reason=f'{tally["match"]} series' + (f', +{extra} extra from niio' if extra else ''))
            else:
                res.update(outcome='differs',
                           reason='; '.join(notes[:3])[:200] + (f' (+{len(notes) - 3} more)' if len(notes) > 3 else ''))
            res['tally'] = tally
            if side:
                res['sidecar'] = sorted(side)
    except Exception as e:
        res.update(outcome='harness-error', reason=repr(e)[:150])
    finally:
        shutil.rmtree(t, ignore_errors=True)
    return res



NII_EXT = ('.nii', '.nii.gz', '.nii.zst')


def worker(path):
    import numpy as np, nibabel as nib  # child process, prints one JSON line
    sys.path.insert(0, os.path.join(HERE, '..', 'bindings', 'python'))
    res = {}
    try:
        import niio
        v = niio.load(path)
        res['ours'] = dict(shape=list(v.array.shape), dtype=str(v.array.dtype),
                           affine=np.asarray(v.affine).tolist(),
                           slope=float(v.scl_slope), inter=float(v.scl_inter))
        ours = np.asarray(v.array)
    except Exception as e:
        res['ours_err'] = repr(e)[:150]
    try:
        im = nib.load(path)
        if not hasattr(im, 'affine'):  # CIFTI: raw NIfTI-2 container
            im = nib.Nifti2Image.from_filename(path)
        raw = np.asanyarray(im.dataobj.get_unscaled() if hasattr(im.dataobj, 'get_unscaled') else im.dataobj)
        res['ref'] = dict(shape=list(raw.shape), dtype=str(raw.dtype.newbyteorder('=')),
                          affine=np.asarray(im.affine).tolist())
        sl, ic_ = getattr(im.dataobj, 'slope', None), getattr(im.dataobj, 'inter', None)
        res['ref']['slope'] = 1.0 if sl is None else float(sl)
        res['ref']['inter'] = 0.0 if ic_ is None else float(ic_)
        if 'ours' in res:
            same = (raw.shape == ours.shape and raw.dtype.newbyteorder('=') == ours.dtype
                    and np.array_equal(raw, ours, equal_nan=raw.dtype.kind == 'f'))
            res['data'] = bool(same)
    except Exception as e:
        res['ref_err'] = repr(e)[:150]
    print(json.dumps(res))


def nifti_case(path, rel, timeout):
    r = {'id': rel, 'kind': 'nifti'}
    try:
        p = subprocess.run([sys.executable, os.path.abspath(__file__), '--worker', path],
                           capture_output=True,
                           text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        r.update(outcome='CRASH', reason='timeout')
        return r
    if p.returncode != 0:
        r.update(outcome='CRASH', reason=f'rc={p.returncode} ' + (p.stderr.strip().splitlines() or [''])[-1][:100])
        return r
    try:
        d = json.loads(p.stdout.strip().splitlines()[-1])
    except Exception:
        r.update(outcome='harness-error', reason=p.stdout[-100:])
        return r
    if 'ours_err' in d and 'ref_err' in d:
        r.update(outcome='both-fail', reason=d['ours_err'][:100])
    elif 'ours_err' in d:
        r.update(outcome='nibabel-only', reason=d['ours_err'][:100])
    elif 'ref_err' in d:
        r.update(outcome='niio-only', reason=d['ref_err'][:100])
    else:
        import numpy as np
        o, f = d['ours'], d['ref']
        why = []
        if o['shape'] != f['shape']:
            why.append(f'shape {f["shape"]} vs {o["shape"]}')
        elif o['dtype'] != f['dtype']:
            why.append(f'dtype {f["dtype"]} vs {o["dtype"]}')
        elif not d.get('data'):
            why.append('voxels differ')
        if not np.allclose(np.array(o['affine']), np.array(f['affine']), atol=1e-4):
            why.append('affine differs')
        def close(x, y):
            return abs(x - y) <= 1e-6 * max(1, abs(y))
        if not (close(o['slope'], f['slope']) and close(o['inter'], f['inter'])):
            why.append(f'scaling {f["slope"]},{f["inter"]} vs {o["slope"]},{o["inter"]}')
        r.update(outcome='differs' if why else 'identical', reason='; '.join(why))
    return r


def discover_public(root, only):
    dcm, nii = [], []
    for dp, dns, fns in os.walk(root):
        dns[:] = [d for d in dns if d != '.git']
        for f in sorted(fns):
            p = os.path.join(dp, f)
            rel = os.path.relpath(p, root)
            if only and not fnmatch.fnmatch(rel, only):
                continue
            if f.lower().endswith(NII_EXT):
                nii.append((p, rel))
            elif is_dicom(p):
                dcm.append((p, rel))
    return dcm, nii


def dicom_case(path, rel, timeout):
    t = tempfile.mkdtemp(prefix='pub_')
    try:
        os.symlink(os.path.abspath(path), os.path.join(t, os.path.basename(path)))
        r = run_case({'id': rel, 'issue': rel, 'kind': 'dicom', 'n': 1, 'dir': t}, timeout)
        r['id'] = rel
        r['kind'] = 'dicom'
        return r
    finally:
        shutil.rmtree(t, ignore_errors=True)



def compare(datadir, sets, only=None, timeout=180, jobs=4):
    work = []     # (set, function, case, timeout)
    if 'issues' in sets:
        work += [('issues', run_case, c, timeout) for c in discover_issues(datadir, only)]
    if 'public' in sets:
        dcm, nii = discover_public(os.path.join(datadir, 'public'), only)
        work += [('public', lambda c, t: dicom_case(c[0], c[1], t), c,
                  min(timeout, 120)) for c in dcm]
        work += [('public', lambda c, t: nifti_case(c[0], c[1], t), c,
                  min(timeout, 120)) for c in nii]
    print(f'{len(work)} cases', flush=True)
    results = []
    with ThreadPoolExecutor(jobs) as ex:
        for j, r in zip(work, ex.map(lambda j: j[1](j[2], j[3]), work)):
            r['set'] = j[0]
            results.append(r)
            print(f'{r["outcome"]:14} {r["id"]}  {r.get("reason", "")[:90]}', flush=True)
    for r in results:
        r['known'] = next((v for g, v in KNOWN_DIVERGENCE.items() if fnmatch.fnmatch(r['id'], g)),
                          '')
    return results


def counts(results):
    out = {}
    for r in results:
        k = f'{r["set"]}/{r["kind"]}:{r["outcome"]}'
        out[k] = out.get(k, 0) + 1
    return out


def strict_failures(results):
    return [r['id'] for r in results if (r['id'] in MUST_MATCH and r['outcome'] != 'identical')
            or (r['outcome'] == 'CRASH' and not r['known'])]


def write_report(results, path, date=None, dcm2niix=None):
    results = [r for r in results if r['set'] != 'issues']  # issue cases are not published
    date = date or time.strftime('%Y-%m-%d')
    if dcm2niix is None:
        out = subprocess.run(['dcm2niix', '-v'], capture_output=True, text=True).stdout
        dcm2niix = next(iter(re.findall(r'v\d+\.\d+\.\d{8}', out)), 'unknown')
    groups = sorted({(r['set'], r['kind']) for r in results})
    outcomes = sorted({r['outcome'] for r in results})
    n = counts(results)
    side = Counter(tag for r in results for tag in r.get('sidecar', []))
    shown = sorted((r for r in results if r['outcome'] in ('CRASH', 'harness-error', 'differs')),
                   key=lambda r: (r['outcome'], r['set'], r['id']))
    lines = [f'- **Comparison:** Generated by `test/test_external.py` ({date}, dcm2niix {dcm2niix}). '
             'Regenerate: `python test/data/fetch_data.py DIR --tier all`, then '
             '`python test/test_external.py DIR` (public DICOM / NIfTI sets). All cases are in '
             '`DIR/external_compare.json`.',
             '  identical = voxels and affine match (DICOM: in canonical orientation for every dcm2niix series; NIfTI: '
             'raw voxels, dtype, affine, scaling vs nibabel); CRASH = niio signal / timeout.', '',
             '  | set / kind | ' + ' | '.join(outcomes) + ' |',
             '  |---|' + '---:|' * len(outcomes)]
    lines += [f'  | {s} / {k} | ' + ' | '.join(str(n.get(f'{s}/{k}:{o}', 0)) for o in outcomes) + ' |'
              for s, k in groups]
    lines += ['', '  Sidecar fields that differ (number of cases): '
              + (', '.join(f'{tag} {c}' for tag, c in side.most_common()) or 'none') + '.', '',
              '- **Comparison, differences and crashes:** accepted ones are explained in `KNOWN_DIVERGENCE` in',
              '  `test/test_external.py`.', '',
              '  | case | outcome | reason |', '  |---|---|---|']
    lines += [f'  | {r["id"]} | {r["outcome"]} | {r.get("reason", "").replace("|", "/")} |' for r in shown]
    start, end = '<!-- external:start -->\n', '<!-- external:end -->'
    with open(path) as f:
        head, rest = f.read().split(start)
    tail = rest.split(end)[1]
    with open(path, 'w') as f:
        f.write(head + start + '\n'.join(lines) + '\n' + end + tail)


@pytest.mark.external
@pytest.mark.parametrize('kind', ['issues', 'public'])
def test_external(kind, note):
    common.need(*common.REF_DEPS, 'pydicom')
    if not os.path.isdir(os.path.join(common.DATA, kind)):
        pytest.skip(f'no {kind}/ in {common.DATA} (test/data/fetch_data.py {common.DATA} --tier all)')
    results = compare(common.DATA, (kind,))
    json.dump(results, open(os.path.join(common.DATA, f'external_compare_{kind}.json'), 'w'),
              indent=1)
    assert results, f'no cases in {common.DATA}/{kind}'
    assert not (bad := strict_failures(results)), f'not identical / crashed: {bad}'
    note(counts(results))


def main():
    if len(sys.argv) == 3 and sys.argv[1] == '--worker':
        return worker(sys.argv[2])
    ap = argparse.ArgumentParser()
    ap.add_argument('datadir')
    ap.add_argument('--set', choices=('issues', 'public', 'all'), default='all')
    ap.add_argument('--only')
    ap.add_argument('--timeout', type=int, default=180)
    ap.add_argument('--jobs', type=int, default=4)
    ap.add_argument('--write', default=os.path.join(HERE, '..', 'README.md'))
    ap.add_argument('--strict', action='store_true')
    a = ap.parse_args()
    sets = ('issues', 'public') if a.set == 'all' else (a.set,)
    results = compare(a.datadir, sets, a.only, a.timeout, a.jobs)
    json.dump(results, open(os.path.join(a.datadir, 'external_compare.json'), 'w'), indent=1)
    write_report(results, a.write)
    print(counts(results))
    if a.strict and (bad := strict_failures(results)):
        print('STRICT FAIL:', bad)
        sys.exit(1)


if __name__ == '__main__':
    main()
