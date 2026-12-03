// usage: node scripts/smoke_npm.mjs <nii file>, against an INSTALLED npm package (imports it by name)
import fs from 'node:fs';
import { init } from 'niio';
const niio = await init();
const v = niio.loadNifti(new Uint8Array(fs.readFileSync(process.argv[2])));
const { dtype, shape, spacing, affine, sclSlope, sclInter } = v;
const orig = v.copyData(), arr = v.array.slice(), plan = niio.orientPlan(affine, shape);
const canon = niio.reorient(arr, shape, plan);
const back = niio.reorient(canon, [...plan.shape, ...shape.slice(3)], plan, { inverse: true });
const written = niio.writeNifti({ dtype, shape, spacing, affine, sclSlope, sclInter, data: back });
const out = niio.loadNifti(written);
const ok = Buffer.from(out.data).equals(Buffer.from(orig)) && out.shape.join() === shape.join();
console.log(ok ? 'pipeline: voxels reproduced exactly' : 'pipeline: MISMATCH');
process.exit(ok ? 0 : 1);
