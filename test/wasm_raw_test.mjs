// raw wasm exports (no niio.js) against the native build, run by test/test_wasm.py
//   node wasm_raw_test.mjs nifti <fixture_dir>
//   node wasm_raw_test.mjs reorient <fixture_dir> [<canon.json>]   (canon.json: for test_reorient)
//   node wasm_raw_test.mjs dicom <dicom_dir>
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';

const bin = new URL('../zig-out/bin/', import.meta.url);
const wasm = fs.readFileSync(new URL('niio.wasm', bin));
const exe = new URL('niio', bin).pathname;
const x = (await WebAssembly.instantiate(wasm, {})).instance.exports;
const u8 = (p, n) => new Uint8Array(x.memory.buffer, p, n); // views die when a call grows memory
const dv = (p) => new DataView(x.memory.buffer, p);
const u32 = (p, o) => dv(p).getUint32(o, true);
const f64 = (p, o) => dv(p).getFloat64(o, true);
const u64 = (p, o) => Number(dv(p).getBigUint64(o, true));
const put = (b) => { const p = x.malloc(b.length || 1); u8(p, b.length).set(b); return p; };
const cString = (p) => { const b = u8(p); return Buffer.from(b.subarray(0, b.indexOf(0))).toString('latin1'); };
const error = () => cString(x.niio_error());
// struct offsets (src/c_api_common.zig)
const layout = Object.fromEntries(cString(x.niio_abi_layout()).split('; ').map((part) => {
  const [head, fields] = part.split(': ');
  const offsets = fields.split(' ').map((f) => f.split('@')).map(([k, o]) => [k, +o]);
  return [head.split(' ')[0], { size: +head.split(' ')[1], ...Object.fromEntries(offsets) }];
}));
const I = layout.Info, S = layout.Series;
const niftis = (dir) =>
  fs.readdirSync(dir).filter((f) => /\.nii(\.gz|\.zst)?$/.test(f)).sort();
const data = (info) => u8(u64(info, I.data), u64(info, I.data_len));
const shapeOf = (info) => Array.from({ length: 7 }, (_, i) => u64(info, I.shape + 8 * i));
const open = (p, n, flags = 0) => { // bytes already in wasm; (0, 0) on error
  const img = x.niio_open_memory(p, BigInt(n), 0, 0n, flags);
  return [img, img ? x.niio_get_info(img) : 0];
};
function writeNifti(info) { // null on failure
  const pl = x.malloc(8), b = x.niio_save_memory(info, 0, 0, pl);
  const out = b ? u8(b, Number(dv(pl).getBigUint64(0, true))).slice() : null;
  x.niio_free(b); x.free(pl);
  return out;
}
function newInfo(dtype, shape7, bytes, ndim = 7) { // returns [info, data pointer]
  const p = put(bytes), info = x.malloc(I.size);
  x.niio_info_init(info);
  const d = dv(info);
  d.setUint32(I.dtype, dtype, true); d.setUint32(I.ndim, ndim, true);
  shape7.forEach((v, i) => d.setBigUint64(I.shape + 8 * i, BigInt(v), true));
  d.setBigUint64(I.data, BigInt(p), true); d.setBigUint64(I.data_len, BigInt(bytes.length), true);
  return [info, p];
}

function nifti(dir) {
  const tmp = `${os.tmpdir()}/niio_wasm_test`;
  let n = 0, fails = 0, wn = 0, wfails = 0, nfv = 0;
  const same = (a, b) => Buffer.from(a).equals(Buffer.from(b));
  const report = (ok, what, f) => { wn++; if (!ok) { wfails++; console.log('FAIL', what, f); } };

  const opened = []; // [image, input] of reloads, closed at the end
  const reload = (bytes) => {
    const p = put(bytes), [img, info] = open(p, bytes.length);
    opened.push([img, p]);
    return info;
  };
  function sameInfo(a, b) { // geometry, scaling and voxels
    const A = u8(0, x.memory.buffer.byteLength);
    const header = [[I.dtype, 8], [I.shape, 56], [I.spacing, 56], [I.affine, 128],
                    [I.scl_slope, 16], [I.cal_min, 16]];
    const sameAt = ([o, l]) => same(A.subarray(a + o, a + o + l), A.subarray(b + o, b + o + l));
    return header.every(sameAt) && same(data(a), data(b));
  }

  for (const f of niftis(dir)) {
    const bytes = fs.readFileSync(`${dir}/${f}`), p = put(bytes), [img, info] = open(p,
                                                                                     bytes.length);
    execFileSync(exe, ['raw', `${dir}/${f}`, tmp]);
    const ok = !!info && same(data(info), fs.readFileSync(tmp));
    if (info) {
      // loads back identically, and native `convert` reproduces it byte for byte
      const w = writeNifti(info);
      let ref = null;
      if (w !== null) {
        fs.writeFileSync(`${tmp}.in.nii`, w);
        execFileSync(exe, ['convert', `${tmp}.in.nii`, `${tmp}.nii`]);
        ref = fs.readFileSync(`${tmp}.nii`);
      }
      report(w !== null && same(w, ref) && sameInfo(info, reload(w)), 'write', f);
      // ndim 3, first volume of the full load
      const ndim = u32(info, I.ndim), nt = ndim >= 4 ? shapeOf(info)[3] : 1, full = Buffer.from(data(info));
      const copy = put(u8(info, I.size).slice()); // descrip at 148, xyzt_units at 123
      dv(copy).setInt32(I.xyzt_units, 10, true);
      u8(copy + I.descrip, 80).fill(65);
      const w2 = writeNifti(copy);
      report(w2 !== null && same(w2.subarray(148, 228), Buffer.alloc(80, 'A')) && w2[123] === 10 &&
        sameInfo(info, reload(w2)), 'descrip/units', f);
      x.free(copy);
      const [fimg, fi] = open(p, bytes.length, 1);
      report(!!fi && u32(fi, I.ndim) === Math.min(ndim, 3) && shapeOf(fi)[3] === 1 &&
        same(data(fi), full.subarray(0, full.length / nt)), 'first volume', f);
      x.niio_close(fimg);
      nfv += ndim >= 4;
    } else { wn += 3; wfails += 3; }
    for (const [i, q] of opened.splice(0)) { x.niio_close(i); x.free(q); }
    x.niio_close(img); x.free(p);
    n++; if (!ok) { fails++; console.log('FAIL', f); }
  }
  { // every header field and extensions: wasm write -> native convert is byte-identical, and wasm
    const mp = x.malloc(I.size), dp = x.malloc(24); // Info, voxels
    const ext = Buffer.alloc(48); // two records: 16 + 32 bytes
    ext.writeInt32LE(16, 0); ext.writeInt32LE(4, 4); ext.write('<a/>', 8);
    ext.writeInt32LE(32, 16); ext.writeInt32LE(44, 20); ext.write('{"b": 1}', 24);
    const ep = put(ext);
    // qform differs from the sform, spacing 1
    const rotation = [0, -1, 0, 10, 1, 0, 0, 20, 0, 0, 1, 30, 0, 0, 0, 1];
    const fill = (extLen, qform = rotation) => {
      u8(mp, I.size).fill(0);
      const d = dv(mp);
      d.setUint32(I.dtype, 0, true); d.setUint32(I.ndim, 3, true); // u8, 2 x 3 x 4
      d.setBigUint64(I.data, BigInt(dp), true); d.setBigUint64(I.data_len, 24n, true);
      new BigUint64Array(x.memory.buffer, mp + I.shape, 7).set([2n, 3n, 4n, 1n, 1n, 1n, 1n]);
      // contiguous
      const spacingAffine = [1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 5, 0, 1, 0, 6, 0, 0, 1, 7, 0, 0, 0, 1, 1,
                             0];
      new Float64Array(x.memory.buffer, mp + I.spacing, 25).set(spacingAffine);
      d.setInt32(I.sform_code, 4, true); d.setInt32(I.qform_code, 2, true);
      d.setInt32(I.dim_info, 0x39, true); d.setInt32(I.slice_code, 3, true); d.setInt32(I.xyzt_units, 3 | 16, true);
      d.setBigInt64(I.slice_start, 1n, true); d.setBigInt64(I.slice_end, 4n, true);
      d.setFloat64(I.slice_duration, 0.5, true); d.setFloat64(I.toffset, -2, true);
      qform.forEach((q, i) => d.setFloat64(I.qform + 8 * i, q, true));
      d.setBigUint64(I.extensions, BigInt(ep), true); d.setBigUint64(I.extensions_len,
                                                                     BigInt(extLen), true);
    };
    const write = (extLen, qform) => {
      fill(extLen, qform);
      u8(mp + I.descrip, 80).set(Buffer.from('header fields'));
      return writeNifti(mp);
    };
    const w = write(48);
    fs.writeFileSync(`${tmp}.h.nii`, w);
    execFileSync(exe, ['convert', `${tmp}.h.nii`, `${tmp}.h2.nii`]);
    const lp = put(w), [img, info] = open(lp, w.length), d = dv(info);
    const q = Array.from(new Float64Array(x.memory.buffer, info + I.qform, 16));
    const extBack = u8(u64(info, I.extensions), u64(info, I.extensions_len));
    report(same(w, fs.readFileSync(`${tmp}.h2.nii`)), 'header write == native convert');
    const intFields = ['sform_code', 'qform_code', 'dim_info', 'slice_code', 'xyzt_units'];
    const ints = intFields.map((k) => d.getInt32(I[k], true));
    report(!!info && ints.join() === '4,2,57,3,19' && d.getBigInt64(I.slice_start, true) === 1n &&
      d.getBigInt64(I.slice_end, true) === 4n && d.getFloat64(I.slice_duration, true) === 0.5 &&
      d.getFloat64(I.toffset, true) === -2 && q.every((v, i) => Math.abs(v - rotation[i]) < 1e-5) &&
      same(extBack, ext) && cString(info + I.descrip) === 'header fields', 'header read back');
    x.niio_close(img); x.free(lp);
    // overrunning record, short tail
    report(write(40) === null && error().length > 0 && write(4) === null && write(48) !== null,
      'bad extension blocks rejected');
    const zeros = write(0, new Array(16).fill(0)), zl = put(zeros);
    const [zimg, zinfo] = open(zl, zeros.length);
    const qformOut = new Float64Array(x.memory.buffer, zinfo + I.qform, 16);
    report(qformOut.every((v) => v === 0), 'qform = affine reads as zeros');
    x.niio_close(zimg); x.free(zl);
    [mp, dp, ep].forEach((p) => x.free(p));
  }
  { // error paths: size mismatch, bad dtype, bad ndim, a compressed container (not in wasm)
    const [info, dp] = newInfo(0, [2, 2, 2, 1, 1, 1, 1], new Uint8Array(8), 3);
    const call = (dt, nd, len, container = 0) => {
      const d = dv(info), pl = x.malloc(8);
      d.setUint32(I.dtype, dt, true); d.setUint32(I.ndim, nd, true);
      d.setBigUint64(I.data_len, BigInt(len), true);
      const b = x.niio_save_memory(info, container, 0, pl);
      const r = b ? 'ok' : error();
      x.niio_free(b); x.free(pl);
      return r;
    };
    const got = [call(3, 3, 8), call(99, 3, 8), call(0, 0, 8), call(0, 8, 8), call(0, 3, 8, 1),
                 call(0, 3, 8)];
    x.free(info); x.free(dp);
    report(got.join() === 'DataSizeMismatch,BadInfo,BadInfo,BadInfo,UnsupportedFormat,ok',
           'write errors', got.join());
  }
  console.log(`wasm: ${n - fails}/${n} match native, ` +
    `write + first-volume ${wn - wfails}/${wn} (${nfv} 4D)`);
  process.exit(fails || wfails ? 1 : 0);
}

function reorientTest(dir, outFile) {
  const canonOut = {};
  let fails = 0, n = 0;
  const check = (ok, what) => { n++; if (!ok) { fails++; console.log('FAIL', what); } };
  const same = (a, b) => typeof a !== 'string' && Buffer.from(a).equals(Buffer.from(b));
  const prod = (a) => a.reduce((p, q) => p * q, 1);
  const matmul = (a, b) => Array.from({ length: 16 }, (_, k) =>
    [0, 1, 2, 3].reduce((s, j) => s + a[4 * (k >> 2) + j] * b[4 * j + (k & 3)], 0));

  function plan(affine, shape3, codes = 'RAS') { // null on error
    const [a, s, c, pp, pf, pt] = [128, 24, 4, 12, 12, 128].map((len) => x.malloc(len));
    new Float64Array(x.memory.buffer, a, 16).set(affine);
    new BigUint64Array(x.memory.buffer, s, 3).set(shape3.map(BigInt));
    let r = null;
    u8(c, 4).set([...Buffer.from(codes, 'latin1'), 0].slice(0, 4));
    if (x.niio_orient_plan(a, s, c, pp, pf, pt) === 0) {
      const t = Array.from(new Float64Array(x.memory.buffer, pt, 16));
      r = { perm: [...new Int32Array(x.memory.buffer, pp, 3)],
           flip: [...new Int32Array(x.memory.buffer, pf, 3)], t };
    }
    [a, s, c, pp, pf, pt].forEach((p) => x.free(p));
    return r;
  }
  // `shape7`: input shape; returns a copy of the result or the error name
  const elementDtype = { 1: 0, 2: 2, 3: 10, 4: 4, 8: 6 };
  function reorient(bytes, shape7, esize, pl, flags, dtype = elementDtype[esize]) {
    const [info, i] = newInfo(dtype, shape7, bytes);
    const outLen = flags & 2 ? 4 * bytes.length / esize : bytes.length;
    const [o, pp, pf] = [x.malloc(outLen), x.malloc(12), x.malloc(12)];
    new Int32Array(x.memory.buffer, pp, 3).set(pl.perm);
    new Int32Array(x.memory.buffer, pf, 3).set(pl.flip);
    const rc = x.niio_transform(info, pp, pf, flags, o, BigInt(outLen));
    const out = rc === 0 ? u8(o, outLen).slice() : error();
    [info, i, o, pp, pf].forEach((q) => x.free(q));
    return out;
  }

  for (const f of niftis(dir).filter((f) => !f.includes('_stream'))) {
    const bytes = fs.readFileSync(`${dir}/${f}`), p = put(bytes), [img, info] = open(p,
                                                                                     bytes.length);
    if (!info) { check(false, `load ${f}`); x.free(p); continue; }
    const dtype = u32(info, I.dtype), len = u64(info, I.data_len), shape = shapeOf(info);
    const affine = Array.from(new Float64Array(x.memory.buffer, info + I.affine, 16));
    const esize = len / prod(shape), voxels = data(info).slice();
    const pl = plan(affine, shape.slice(0, 3));
    const cshape = [...pl.perm.map((a) => shape[a]), ...shape.slice(3)];
    const canon = reorient(voxels, shape, esize, pl, 0);
    check(same(reorient(canon, cshape, esize, pl, 1), voxels), `roundtrip ${f}`);
    check(JSON.stringify(plan(affine, shape.slice(0, 3), 'ras')) === JSON.stringify(pl),
          `codes are case-insensitive ${f}`);
    for (const codes of ['', 'LPS', 'PIR']) {
      const q = codes ? plan(affine, shape.slice(0, 3), codes) : pl;
      const qshape = [...q.perm.map((a) => shape[a]), ...shape.slice(3)];
      const out = codes ? reorient(voxels, shape, esize, q, 0) : canon;
      if (codes) check(same(reorient(out, qshape, esize, q, 1), voxels), `roundtrip ${codes} ${f}`);
      if (outFile) {
        const data = Buffer.from(out).toString('base64');
        canonOut[codes ? `${f}|${codes}` : f] = { shape: qshape, affine: matmul(affine, q.t), dtype,
                                                 esize, data };
      }
    }
    x.niio_close(img); x.free(p);
  }

  // two volumes, odd shapes
  const perms = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]];
  for (const shape3 of [[5, 3, 7], [1, 4, 3], [33, 2, 9]]) for (const esize of [1, 2, 3, 4, 8]) {
    const shape = [...shape3, 2, 1, 1, 1];
    const data = new Uint8Array(prod(shape) * esize).map((_, i) => (i * 131 + 7) & 255);
    for (const perm of perms) for (let fl = 0; fl < 8; fl++) {
      const pl = { perm, flip: [fl & 1, (fl >> 1) & 1, fl >> 2] };
      const cs = [...perm.map((a) => shape3[a]), 2, 1, 1, 1];
      const c = reorient(data, shape, esize, pl, 0);
      let ok = same(reorient(c, cs, esize, pl, 1), data);
      // naive lookup: corners and an edge point
      const points = [[0, 0, 0], [cs[0] - 1, cs[1] - 1, cs[2] - 1], [cs[0] >> 1, cs[1] - 1, 0]];
      for (const [u, v, w] of ok ? points : []) {
        const uu = [u, v, w], iv = [0, 0, 0];
        for (let q = 0; q < 3; q++) iv[perm[q]] = pl.flip[q] ? cs[q] - 1 - uu[q] : uu[q];
        const si = iv[0] + shape3[0] * (iv[1] + shape3[1] * iv[2]), di = u + cs[0] * (v + cs[1] * w);
        for (let e = 0; e < esize; e++) ok &&= c[di * esize + e] === data[si * esize + e];
      }
      check(ok, `48-combo ${shape3} esize ${esize} perm ${perm} flip ${pl.flip}`);
    }
  }

  { // error paths
    const d = new Uint8Array(8), sh = [2, 2, 2, 1, 1, 1, 1];
    const good = { perm: [0, 1, 2], flip: [0, 0, 0] };
    check(reorient(d, sh, 1, good, 0, 99) === 'BadInfo', 'bad dtype');
    check(reorient(d, sh, 2, good, 0) === 'DataSizeMismatch', 'size mismatch');
    check(reorient(new Uint8Array(32), sh, 4, good, 2, 8) === 'UnsupportedCast',
          'no casting in wasm');
    check(reorient(d, sh, 1, good, 4) === 'BadFlags', 'scaling without the cast');
    check(reorient(d, sh, 1, { ...good, perm: [0, 0, 2] }, 0) === 'BadPlan', 'bad permutation');
    check(reorient(d, sh, 1, { ...good, perm: [0, 1, 3] }, 0) === 'BadPlan', 'axis out of range');
    const id = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1];
    check(['RAX', 'RRS', 'LRA', 'RA\0'].every((c) => plan(id, [2, 2, 2], c) === null),
          'bad axis codes');
  }
  if (outFile) fs.writeFileSync(outFile, JSON.stringify(canonOut));
  console.log(`wasm reorient: ${n - fails}/${n} ok`);
  process.exit(fails ? 1 : 0);
}

function dicom(dir) {
  const walk = (d) => fs.readdirSync(d, { withFileTypes: true })
    .flatMap((e) => (e.isDirectory() ? walk(path.join(d, e.name)) : [path.join(d, e.name)]));
  // src_files index this
  const added = walk(dir).map((f) => fs.readFileSync(f)).filter((b) => b.length);
  const convert = (series = -(2 ** 31)) => { // the inputs are freed right after
    const ptrs = added.map(put), pf = x.malloc(4 * added.length), ps = x.malloc(8 * added.length);
    new Uint32Array(x.memory.buffer, pf, added.length).set(ptrs);
    new BigUint64Array(x.memory.buffer, ps, added.length).set(added.map((b) => BigInt(b.length)));
    const d = x.niio_dicom_open_memory(pf, ps, added.length, series);
    [pf, ps, ...ptrs].forEach((p) => x.free(p));
    return d;
  };
  const all = convert(), n = x.niio_dicom_count(all), tmp = fs.mkdtempSync(path.join(os.tmpdir(),
                                                                                     'niio-'));
  execFileSync(exe, ['dicom', dir, tmp, 'nii'], { stdio: 'ignore' });
  const num = (f) => +f.replace('.nii', '').split('_').pop();
  const files = fs.readdirSync(tmp).filter((f) => f.endsWith('.nii')).sort((a, b) => num(a) - num(b));
  let bad = 0;
  const fail = (...a) => { bad++; console.log('FAIL', ...a); };
  const close = (a, b) => Math.abs(a - b) <= 1e-6 * Math.max(1, Math.abs(b));
  if (files.length !== n) fail(`series count wasm ${n} vs native ${files.length}`);
  for (let i = 0; i < Math.min(n, files.length); i++) { // a series starts with its info
    const s = x.niio_dicom_get(all, i), nii = fs.readFileSync(path.join(tmp, files[i]));
    const ref = nii.subarray(nii.readUInt16LE(0) === 348 ? 352 : 540); // header 348 + 4 extender
    const slope = f64(s, I.scl_slope), inter = f64(s, I.scl_inter); // the rescale reaches JS too
    const scaled = close(slope, nii.readFloatLE(112)) && close(inter, nii.readFloatLE(116));
    if (!Buffer.from(data(s)).equals(ref) || !scaled) fail(files[i], slope, inter);
  }
  let mapped = 0; // the UID must occur in the mapped file
  for (let i = 0; i < n; i++) {
    const s = x.niio_dicom_get(all, i), shape = shapeOf(s), nSlices = shape[2] * (u32(s, I.ndim) >= 4 ? shape[3] : 1);
    const array = (o) => new Uint32Array(x.memory.buffer.slice(u64(s, o), u64(s, o) + 4 * nSlices));
    const [srcFiles, frames] = [array(S.src_files), array(S.src_frames)];
    const uids = Buffer.from(u8(u64(s, S.sop_uids), u64(s, S.sop_uids_len))).toString('latin1').split('\0');
    uids.pop(); // after the last NUL
    const ok = uids.length === nSlices && frames.length === nSlices &&
      new Set(srcFiles).size === u32(s, S.n_files) &&
      srcFiles.every((f, k) => f < added.length && (!uids[k] || added[f].includes(uids[k])));
    if (ok) mapped++; else fail('source mapping, series', u32(s, S.series_number), nSlices,
                                uids.length);
  }
  // copy first: later calls replace them
  const bySeries = new Map(), number = (d, i) => u32(x.niio_dicom_get(d, i), S.series_number) | 0;
  for (let i = 0; i < n; i++) {
    bySeries.set(number(all, i), [...bySeries.get(number(all, i)) ?? [],
                                  Buffer.from(data(x.niio_dicom_get(all, i)))]);
  }
  for (const [sn, want] of [...bySeries].slice(0, 4)) {
    const one = convert(sn), k = x.niio_dicom_count(one);
    const same = want.every((w, i) => number(one, i) === sn && w.equals(data(x.niio_dicom_get(one,
                                                                                              i))));
    if (k !== want.length || !same) fail('one series', sn, k, want.length);
    x.niio_dicom_close(one);
  }
  const none = convert(-123456);
  if (x.niio_dicom_count(none) !== 0) fail('one series of a missing number');
  if (x.niio_dicom_get(all, n) !== 0 || error() !== 'BadIndex') fail('index past the end');
  x.niio_dicom_close(none);
  console.log(`source mapping ok for ${mapped}/${n} series`);
  x.niio_dicom_close(all); fs.rmSync(tmp, { recursive: true });
  console.log(`wasm dicom: ${n - bad}/${n} series identical to native`);
  process.exit(bad ? 1 : 0);
}

const [cmd, ...args] = process.argv.slice(2);
const run = { nifti, reorient: reorientTest, dicom }[cmd];
if (!run) {
  console.log('usage: node wasm_raw_test.mjs nifti|reorient|dicom <dir> [<canon.json>]');
  process.exit(2);
}
run(...args);
