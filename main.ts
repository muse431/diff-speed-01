// main.ts — the program the harness runs (`node /bot/main.ts`, node22).
// Reads every case from /input/cases.json, answers each, writes
// /output/answers.json (a JSON array of the answers, in the cases' order).
// Outside a container MAKEFUN_INPUT_DIR and MAKEFUN_OUTPUT_DIR stand in
// for /input and /output.
//
// Fast path: the cases file is handed to the bundled WebAssembly module as
// raw bytes (no JSON.parse). The module scans the JSON, unescapes and
// tokenizes each case's old/new texts, diffs them, and returns the patches.
// Fallback: if the module is missing or reports an error, the cases are
// parsed with JSON.parse and answered with solve.js's run() instead.

import { readFileSync, writeFileSync, existsSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { setFlagsFromString } from 'node:v8';

// V8's incremental marking off, set before solve.js is imported so all of
// its work runs under it (the house baseline runs with
// --no-incremental-marking, and an entry may tune V8's flags too).
setFlagsFromString('--no-incremental-marking');

const { run } = (await import(new URL('./solve.js', import.meta.url).href)) as {
  run: (input: unknown) => unknown;
};

const INPUT_DIR = process.env.MAKEFUN_INPUT_DIR ?? '/input';
const OUTPUT_DIR = process.env.MAKEFUN_OUTPUT_DIR ?? '/output';
const HERE = dirname(fileURLToPath(import.meta.url));

const casesJson = readFileSync(join(INPUT_DIR, 'cases.json'));

function runWasm(buf: Buffer): string[] | null {
  try {
    const wasmPath = join(HERE, 'diff.wasm');
    if (!existsSync(wasmPath)) return null;
    const bytes = readFileSync(wasmPath);
    const module = new WebAssembly.Module(bytes);
    const instance = new WebAssembly.Instance(module, {});
    const exports = instance.exports as {
      memory: WebAssembly.Memory;
      diffAll: (ptr: number, len: number) => number;
    };
    const mem = exports.memory;
    // Grow the memory so the whole input fits, with room for scratch/output.
    const needPages = Math.ceil((buf.length + 32 * 1024 * 1024) / 65536);
    const havePages = mem.buffer.byteLength / 65536;
    if (needPages > havePages) mem.grow(needPages - havePages);
    const u8 = new Uint8Array(mem.buffer);
    u8.set(buf, 0);
    const resultsPtr = exports.diffAll(0, buf.length);
    if (!resultsPtr) return null;
    const view = new DataView(mem.buffer);
    const count = view.getInt32(resultsPtr, true);
    if (count <= 0) return null;
    const answers: string[] = [];
    const decoder = new TextDecoder();
    for (let i = 0; i < count; i++) {
      const ptr = view.getInt32(resultsPtr + 4 + i * 8, true);
      const len = view.getInt32(resultsPtr + 8 + i * 8, true);
      if (ptr <= 0 || len < 0) return null;
      answers.push(decoder.decode(u8.subarray(ptr, ptr + len)));
    }
    return answers;
  } catch {
    return null;
  }
}

let answers: unknown[] | null = runWasm(casesJson);
if (answers === null) {
  const cases = JSON.parse(casesJson.toString('utf8')) as { id: string; input: unknown }[];
  answers = [];
  for (const c of cases) answers.push(run(c.input));
}
writeFileSync(join(OUTPUT_DIR, 'answers.json'), JSON.stringify(answers));
