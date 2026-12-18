// Refuse upstream CoreFn before invoking a backend that needs typed layouts.
import fs from 'node:fs';

const file = process.argv[2];
if (!file) {
  console.error('Usage: node tools/check/check-tast.mjs MODULE/corefn.json');
  process.exit(1);
}
const input = JSON.parse(fs.readFileSync(file, 'utf8'));
if (!Array.isArray(input.dataDecls) || !Array.isArray(input.classDecls)) {
  console.error(
    `Test inputs lack TAST declarations: ${file}. Emit typed CoreFn with phpurs --emit-tcorefn.`,
  );
  process.exitCode = 1;
}
