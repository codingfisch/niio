// usage: node test/test.mjs [<nifti_fixture_dir> [<dicom_dir>]]   (needs `npm run build` first)
// defaults: ../../test/data/work/nifti (made by pytest test), ../../test/data/dcm/dcm_qa_philips
import fs from 'node:fs';
import path from 'node:path';
import { init, DTYPES, defaultHeader, regridHeader, gzip } from '../niio.js';

const repo = new URL('../../../', import.meta.url).pathname;
const fixtures = process.argv[2] ?? path.join(repo, 'test/data/work/nifti');
const dicomDir = process.argv[3] ?? path.join(repo, 'test/data/dcm/dcm_qa_philips');
let n = 0, fails = 0;
const check = (ok, what) => { n++; if (!ok) { fails++; console.log('FAIL', what); } };
const bytesOf = (a) => Buffer.from(a.buffer, a.byteOffset, a.byteLength);
const eq = (a, b) => bytesOf(a).equals(bytesOf(b));
const throws = (f) => { try { f(); return false; } catch { return true; } };
const sameArr = (a, b) => a.join() === b.join();

const local = new URL('../niio.wasm', import.meta.url); // else the output of `zig build wasm`
const built = new URL('../../../zig-out/bin/niio.wasm', import.meta.url);
const wasm = fs.existsSync(local) ? undefined : built;
const niio = await init(wasm);
const read = (f) => new Uint8Array(fs.readFileSync(path.join(fixtures, f)));
const names = fs.readdirSync(fixtures).filter((f) => /\.nii(\.gz|\.zst)?$/.test(f)).sort();
// u8 volume filled with `fill`
const tiny = (shape, fill, inst = niio) => inst.loadNifti(inst.writeNifti(
  { dtype: 'u8', shape, data: new Uint8Array(shape.reduce((a, b) => a * b)).fill(fill) }));
const noFlip = { perm: [0, 1, 2], flip: [false, false, false] };
function roundtrip(v) { // the voxels are copied: wasm views die later
  const plan = niio.orientPlan(v.affine, v.shape), arr = v.array.slice();
  const opts = { elementSize: v.dtype === 'rgb24' ? 3 : undefined };
  const canon = niio.reorient(arr, v.shape, plan, opts);
  const cshape = [...plan.shape, ...v.shape.slice(3)];
  return { plan, arr, back: niio.reorient(canon, cshape, plan, { ...opts, inverse: true }) };
}

// 1. containers agree; load -> orientPlan -> reorient -> inverse -> write -> load is exact
for (const f of names.filter((f) => f.endsWith('.nii') && !f.includes('_stream'))) {
  const v = niio.loadNifti(read(f));
  const base = { dtype: v.dtype, shape: v.shape, affine: v.affine, data: v.copyData() };
  for (const ext of ['.gz', '.zst'].filter((e) => names.includes(f + e))) {
    const w = niio.loadNifti(read(f + ext));
    check(eq(w.data, base.data) && sameArr(w.shape, base.shape) && w.dtype === base.dtype,
      `container ${f}${ext}`);
    w.free();
  }
  const v1 = niio.loadNifti(read(f)), { plan, arr, back } = roundtrip(v1);
  check(eq(back, arr), `reorient roundtrip ${f}`);
  check(plan.affine.length === 4 && plan.affine[0].length === 4, 'canonical affine shape');
  const ras = [0, 1, 2].every((j) => { // RAS+: dominant entries on the diagonal, positive
    const col = [0, 1, 2].map((i) => plan.affine[i][j]);
    return col[j] > 0 && col.every((x) => Math.abs(x) <= col[j] + 1e-9);
  });
  check(ras, `canonical affine is RAS+ ${f}`);
  const { dtype, shape, spacing, affine, sclSlope, sclInter, calMin, calMax } = v1;
  const header = { ...v1.header, descrip: 'niio js test' };
  const bytes = niio.writeNifti( // a wasm view as input is copied first
    { dtype, shape, spacing, affine, sclSlope, sclInter, calMin, calMax, header, data: v1.array });
  const v2 = niio.loadNifti(bytes), close = (x, i) => Math.abs(x - base.affine.flat()[i]) < 1e-4;
  check(eq(v2.data, base.data) && v2.dtype === base.dtype && sameArr(v2.shape, base.shape) &&
    v2.affine.flat().every(close), `write/load roundtrip ${f}`);
  check(Buffer.from(bytes.subarray(148, 160)).toString() === header.descrip && v2.header.descrip === header.descrip,
    'descrip');
  v1.free(); v2.free(); v.free();
}

for (const f of names.filter((f) => f.includes('_4d') && !f.includes('_stream'))) {
  const full = niio.loadNifti(read(f)), whole = full.copyData();
  const first = niio.loadNifti(read(f), { firstVolume: true });
  check(first.ndim === 3 && first.shape.length === 3 &&
    eq(first.data, whole.subarray(0, whole.length / full.shape[3])), `firstVolume ${f}`);
  first.free();
}

{ // 3. float32 with scaling (f32 mul, then add)
  const src = new Int16Array([-5, 0, 7, 32767, -32768]), f = Math.fround;
  const v = niio.loadNifti(niio.writeNifti(
    { dtype: 'i16', shape: [5, 1, 1], sclSlope: 0.1, sclInter: 3.3, data: src }));
  const out = v.toFloat32();
  check(Array.from(src).every((x, i) => out[i] === f(f(x * f(0.1)) + f(3.3))), 'toFloat32 scaled');
  v.free();
  const bytes = new Uint8Array([1, 2, 255]);
  const plain = niio.loadNifti(niio.writeNifti({ dtype: 'u8', shape: [3, 1, 1], data: bytes }));
  check(eq(plain.toFloat32(), new Float32Array(bytes)), 'toFloat32 unscaled');
  plain.free();
}

{ // 3b. NIfTI pair / Analyze 7.5 == the .nii
  const data = Int16Array.from({ length: 4 * 3 * 2 * 2 }, (_, i) => i - 7);
  const nii = niio.writeNifti({ dtype: 'i16', shape: [4, 3, 2, 2], spacing: [2, 2, 3, 1], data });
  const img = nii.slice(352), imgGz = await gzip(img);
  for (const magic of ['ni1\0', '\0\0\0\0']) {
    const hdr = nii.slice(0, 348);
    new DataView(hdr.buffer).setFloat32(108, 0, true); // vox_offset 0
    hdr.set(new TextEncoder().encode(magic), 344);
    for (const [bytes, h, what] of [[img, hdr, ''], [imgGz, await gzip(hdr), ' gz']]) {
      const v = niio.loadNifti(bytes, { hdr: h });
      check(eq(v.array, data) && v.shape.join() === '4,3,2,2',
            `pair ${JSON.stringify(magic)}${what}`);
      // Analyze: x flipped, origin at the centre (as nibabel)
      const ax = magic[0] === 'n' ? [2, 0] : [-2, 3];
      check(v.affine[0][0] === ax[0] && v.affine[0][3] === ax[1],
            `pair affine ${JSON.stringify(magic)}${what}`);
      const first = niio.loadNifti(bytes, { hdr: h, firstVolume: true });
      check(eq(first.array, data.subarray(0, 24)) && first.ndim === 3,
            `pair firstVolume ${JSON.stringify(magic)}${what}`);
      first.free();
    }
    check(throws(() => niio.loadNifti(hdr)), '.hdr alone rejected');
  }
  check(throws(() => niio.loadNifti(img, { hdr: nii })), '.nii as hdr rejected');
  check(throws(() => niio.loadNifti(img, { hdr: [1, 2] })), 'hdr must be a Uint8Array');
}

{ // 4. errors and lifetimes
  check(throws(() => niio.loadNifti(new Uint8Array(10))), 'garbage rejected');
  const bad = (spec) => throws(() => niio.writeNifti(spec));
  check(bad({ dtype: 'i16', shape: [2, 2, 2], data: new Int16Array(3) }), 'size mismatch rejected');
  const wide = { dtype: 'u8', shape: [40000, 1, 1], data: new Uint8Array(40000) };
  check(bad(wide), 'dimension > 32767 rejected');
  const u8x8 = new Uint8Array(8);
  check(throws(() => niio.reorient(u8x8, [2, 2, 3], noFlip)), 'reorient shape mismatch rejected');
  const twice = { ...noFlip, perm: [0, 0, 2] };
  check(throws(() => niio.reorient(u8x8, [2, 2, 2], twice)), 'invalid plan rejected');
  const a = tiny([2, 2, 2], 9), b = tiny([2, 2, 2], 4);
  check(a.alive && a.data[0] === 9 && b.data[0] === 4, 'several volumes are alive at once');
  b.free(); b.free();
  check(throws(() => b.data) && a.data[7] === 9, 'freed volume throws, the other stays');
  a.free();
  // compressed input is not kept: no growth
  const gz = await gzip(niio.writeNifti({ dtype: 'u8', shape: [64, 64, 64],
                                         data: new Uint8Array(1 << 18) }));
  niio.loadNifti(gz).free();
  const settled = niio.memoryBytes;
  for (let i = 0; i < 20; i++) niio.loadNifti(gz).free();
  check(niio.memoryBytes === settled, 'no leak across loads');
  // growth detaches old views, the getter renews
  const v = tiny([2, 2, 2], 7), old = v.data, before = niio.memoryBytes;
  niio.reorient(new Uint8Array(64 << 20), [256, 256, 1024], noFlip); // grows through its buffers
  check(niio.memoryBytes > before && old.length === 0 && v.data.length === 8 && v.data[3] === 7,
    'views survive memory growth through the getter');
  v.free();
}

{ // 5. header fields, extensions, orientations
  const header = {
    // a rotation scaled by the spacing
    sformCode: 4, qformCode: 2, qform: [[0, -4, 0, 10], [2, 0, 0, 20], [0, 0, 3, 30], [0, 0, 0, 1]],
    dimInfo: 1 | (2 << 2) | (3 << 4), sliceCode: 3, sliceStart: 1, sliceEnd: 4, sliceDuration: 0.5,
    toffset: -2, xyztUnits: 3 | 16, descrip: 'all fields',
    extensions: [{ code: 4, data: new TextEncoder().encode('<a/>') },
                 { code: 44, data: new Uint8Array(20).fill(7) }],
  };
  const affine = [[-2, 0, 0, 5], [0, 0, 3, 6], [0, 4, 0, 7], [0, 0, 0, 1]];
  const shape = [2, 3, 4], data = new Uint8Array(24).map((_, i) => i);
  const written = niio.writeNifti({ dtype: 'u8', shape, spacing: [2, 4, 3], affine, header, data });
  const v = niio.loadNifti(written);
  const h = v.header, close = (a, b) => a.flat().every((x, i) => Math.abs(x - b.flat()[i]) < 1e-5);
  const plain = ({ qform, extensions, ...rest }) => JSON.stringify(rest);
  check(plain(h) === plain(header) && close(h.qform, header.qform), 'header fields round trip');
  check(h.extensions.length === 2 && h.extensions.every((e, i) => e.code === header.extensions[i].code &&
    eq(e.data, header.extensions[i].data)), 'extensions round trip (padding dropped)');
  check(eq(v.data, data), 'data after extensions');
  // missing or undefined fields take defaults
  check(eq(niio.writeNifti({ ...v, data: v.copyData() }), written),
        'loaded volume writes back identically');
  check(throws(() => niio.writeNifti({ dtype: 'u8', shape, data, affine: [1, 2] })),
        'bad affine rejected');
  const partial = { sformCode: 2, sliceStart: undefined, descrip: 'äöü'.repeat(30) };
  const d = niio.loadNifti(niio.writeNifti({ dtype: 'u8', shape, header: partial, data }));
  const cut = new TextDecoder().decode(new TextEncoder().encode(partial.descrip).subarray(0, 80));
  check(JSON.stringify(d.header) === JSON.stringify({ ...defaultHeader(), sformCode: 2,
                                                     descrip: cut }),
    'partial header, descrip cut to 80 bytes');
  check(throws(() => niio.writeNifti({ dtype: 'u8', shape, header: { sliceStart: 1.5 }, data })),
        'non-integer sliceStart rejected');
  check(throws(() => niio.writeNifti({ dtype: 'u8', shape, header: { dimInfo: 300 }, data })),
        'dimInfo > 255 rejected');
  // RAS is the default; the qform stays in world
  const lps = niio.orientPlan(affine, shape, 'LPS'), ras = niio.orientPlan(affine, shape);
  const axis = (p, w) => {
    const row = p.affine[w].slice(0, 3).map(Math.abs);
    return row.indexOf(Math.max(...row));
  };
  check([0, 1, 2].every((w) => axis(lps, w) === w) && lps.affine[0][0] < 0 && lps.affine[1][1] < 0 &&
    lps.affine[2][2] > 0, 'orientPlan LPS');
  check(JSON.stringify(ras) === JSON.stringify(niio.orientPlan(affine, shape, 'RAS')),
        'orientPlan default RAS');
  check(throws(() => niio.orientPlan(affine, shape,
                                     'RAX')) && throws(() => niio.orientPlan(affine, shape, 'RRS')),
        'bad codes rejected');
  const g = regridHeader(header, ras);
  const newAxis = (i) => ras.perm.indexOf(i - 1) + 1;
  check(g.dimInfo === (newAxis(1) | (newAxis(2) << 2) | (newAxis(3) << 4)), 'regridHeader dimInfo');
  const world = (m, ijk) => [0, 1, 2].map((r) => m[r][0] * ijk[0] + m[r][1] * ijk[1] + m[r][2] * ijk[2] + m[r][3]);
  const t = ras.t, st = world(t, [1, 2, 0]); // both qforms must give the same point
  check(close([world(g.qform, [1, 2, 0])], [world(header.qform, st)]), 'regridHeader qform');
  check(regridHeader(defaultHeader(), ras).qform === null, 'regridHeader keeps a null qform');
  d.free(); v.free();
}

{ // 6. instances share no state
  const other = await init(wasm);
  const a = tiny([2, 2, 2], 1), b = tiny([3, 3, 3], 2, other);
  check(a.alive && a.data.length === 8 && a.data[0] === 1 && b.data.length === 27 &&
    b.data[0] === 2, 'two instances are independent');
  a.free();
  check(b.alive && b.data[26] === 2, 'freeing in one instance leaves the other alone');
  b.free();
}

if (fs.existsSync(dicomDir)) { // 7. DICOM
  const walk = (d) => fs.readdirSync(d, { withFileTypes: true })
    .flatMap((e) => (e.isDirectory() ? walk(path.join(d, e.name)) : [path.join(d, e.name)]));
  const files = walk(dicomDir).map((p) => new Uint8Array(fs.readFileSync(p))).filter((f) => f.length);
  const res = niio.loadDicom(files);
  check(res.length > 0, 'dicom series found');
  for (const s of res) {
    const total = s.nSlices * (s.shape[3] ?? 1), label = `dicom series ${s.seriesNumber}`;
    const sized = [s.sourceFiles, s.sourceFrames, s.sopUids].every((a) => a.length === total);
    const inFile = (u, k) => u === '' || Buffer.from(files[s.sourceFiles[k]]).includes(u);
    check(sized && new Set(s.sourceFiles).size === s.nFiles &&
      s.sourceFiles.every((i) => i < files.length) && s.sopUids.every(inFile) &&
      s.data.length === s.shape.reduce((a, b) => a * b, 1) * DTYPES.find((t) => t.name === s.dtype).bytes,
      `${label} "${s.name}" mapping`);
    check(s.bValues.length === s.nVolumes && s.bVectors.length === s.nVolumes, `${label} b-values`);
    const fsl = s.bvecsFsl(), norm = (k) => Math.hypot(...fsl.map((r) => r[k]));
    const unit = (k) => Math.abs(norm(k) - Math.hypot(...s.bVectors[k]));
    check(fsl.length === 3 && fsl.every((r) => r.length === s.nVolumes) && s.bVectors.every((_, k) => unit(k) < 1e-9),
      `${label} bvecsFsl`);
    check(typeof s.unevenSpacing === 'boolean', `${label} unevenSpacing`);
    check(JSON.stringify(s.header) === JSON.stringify(defaultHeader()), `${label} default header`);
  }
  const wantData = res[0].copyData(), num = res[0].seriesNumber;
  const copies = res.filter((s) => s.seriesNumber === num).length;
  const one = niio.loadDicom(files, { series: num });
  check(one.length === copies && eq(one[0].data, wantData),
    'loadDicom({series}) equals the same series of the full conversion');
  one.free();
  check(throws(() => one[0].data) && res[0].alive, 'one result freed, the other alive');
  check(Array.isArray(res.skipped) && res.skipped.every((k) => typeof k.reason === 'string'),
        'skipped list');
  res.forEach((s) => s.free());
  check(!res[0].alive && throws(() => res[0].data), 'freeing every series frees the result');
  res.free();
  const again = niio.loadDicom(files, { series: num }), { arr, back } = roundtrip(again[0]);
  check(eq(back, arr), 'dicom reorient roundtrip');
  again.free();
} else console.log(`(no DICOM data in ${dicomDir}: DICOM checks skipped)`);

console.log(`js: ${n - fails}/${n} ok`);
process.exit(fails ? 1 : 0);
