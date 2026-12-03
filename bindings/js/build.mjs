// --copy-only: copy an existing zig-out/bin/niio.wasm without running zig (used by `npm pack`)
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
const root = new URL('../../', import.meta.url);
const built = new URL('zig-out/bin/niio.wasm', root);
const dest = new URL('niio.wasm', import.meta.url);
if (!process.argv.includes('--copy-only')) {
  execFileSync('zig', ['build', 'wasm'], { cwd: root.pathname, stdio: 'inherit' });
}
if (fs.existsSync(built)) fs.copyFileSync(built, dest);
else if (!fs.existsSync(dest)) {
  console.error('niio.wasm not found: run `zig build wasm` in the repository root first');
  process.exit(1);
}
console.log(`niio.wasm: ${fs.statSync(dest).size} bytes`);
for (const f of ['src/vendor/THIRD_PARTY.md', 'src/vendor/ZSTD-LICENSE', 'src/dicom/DCM2NIIX-LICENSE']) {
  fs.copyFileSync(new URL(f, root), new URL(f.split('/').pop(), import.meta.url));
}
