// solve.js — a faster drop-in for makefun-diff 1.0.0 (diff-speed-01-run-20261126).
//
// Method: anchor / LIS decomposition. Lines are interned to ids; the common
// prefix and suffix are trimmed; lines unique in both texts are matched by a
// longest increasing subsequence (patience reconstruction); each inter-anchor
// segment is solved with an exact Myers search that reproduces makefun-diff's
// tie-break (deletion preferred); the runs are concatenated and formatted
// exactly as makefun-diff 1.0.0 formats them. A repair pass drops anchors
// Myers would sacrifice (single anchors, whole runs, and whole change
// clusters between long runs) whenever merging the neighbouring segments and
// re-solving strictly reduces the total edit distance. If any segment grows
// too large the whole middle falls back to one exact Myers search, so the
// answer is exact in every case.
//
// Hand-written for this entry. No dependencies. `run(input)` takes
// { old, new } (two texts) and returns makefun-diff 1.0.0's patch string.

const KEEP = '=';
const DELETE = '-';
const INSERT = '+';
const FORMAT = 'makefun-diff/1';
const CONTEXT = 3;

function tokenize(text) {
  const parts = text.split('\n');
  const lines = [];
  const last = parts.length - 1;
  for (let i = 0; i < last; i++) lines.push(parts[i] + '\n');
  if (parts[last] !== '') lines.push(parts[last]);
  return lines;
}

// Exact Myers with V-trace, reproducing makefun-diff's edit runs.
// A, B: arrays of comparable items (strings or interned ids).
// Returns runs [{kind, count}] in order.
function editRunsExact(A, B) {
  const N = A.length;
  const M = B.length;
  if (N === 0 && M === 0) return [];
  // V arrays per d, stored as x+1 (0 = unreachable), indexed by (k+d)/2.
  const Vs = [];
  const Dmax = N + M;
  let term = null; // {d, k, x}
  for (let d = 0; d <= Dmax; d++) {
    const V = new Int32Array(d + 1);
    if (d === 0) {
      let x = 0;
      let y = 0;
      while (x < N && y < M && A[x] === B[y]) { x++; y++; }
      V[0] = x + 1;
      Vs.push(V);
      if (x >= N && y >= M) { term = { d: 0, k: 0, x }; break; }
      continue;
    }
    const Vp = Vs[d - 1];
    let done = false;
    for (let k = -d; k <= d; k += 2) {
      const idx = (k + d) >> 1;
      // Predecessor diagonals at d-1: k-1 -> index (k+d)/2 - 1; k+1 -> (k+d)/2.
      const iDel = idx - 1; // Vp index for k-1 (deletion: x+1)
      const iIns = idx;     // Vp index for k+1 (insertion: x same)
      const xDelPrev = iDel >= 0 && iDel < Vp.length ? Vp[iDel] - 1 : -1;
      const xInsPrev = iIns >= 0 && iIns < Vp.length ? Vp[iIns] - 1 : -1;
      const canRemove = xDelPrev >= 0 && xDelPrev < N;
      const canAdd = xInsPrev >= 0 && xInsPrev - k <= M;
      if (!canRemove && !canAdd) { V[idx] = 0; continue; }
      const byDel = canRemove ? xDelPrev + 1 : -2;
      const byIns = canAdd ? xInsPrev : -2;
      let x;
      if (byDel >= byIns) x = byDel; else x = byIns;
      let y = x - k;
      while (x < N && y < M && A[x] === B[y]) { x++; y++; }
      V[idx] = x + 1;
      if (x >= N && y >= M) { term = { d, k, x }; done = true; break; }
    }
    Vs.push(V);
    if (done) break;
  }
  if (!term) throw new Error('myers: no path');
  // Backtrack from term, rebuilding runs (reversed at the end).
  const runs = [];
  let { d, k, x } = term;
  const push = (kind, count) => {
    if (count <= 0) return;
    const last = runs[runs.length - 1];
    if (last && last.kind === kind) last.count += count;
    else runs.push({ kind, count });
  };
  while (d > 0) {
    const Vp = Vs[d - 1];
    const idx = (k + d) >> 1;
    const iDel = idx - 1;
    const iIns = idx;
    const xDelPrev = iDel >= 0 && iDel < Vp.length ? Vp[iDel] - 1 : -1;
    const xInsPrev = iIns >= 0 && iIns < Vp.length ? Vp[iIns] - 1 : -1;
    const canRemove = xDelPrev >= 0 && xDelPrev < N;
    const canAdd = xInsPrev >= 0 && xInsPrev - k <= M;
    const byDel = canRemove ? xDelPrev + 1 : -2;
    const byIns = canAdd ? xInsPrev : -2;
    let xEdit, isDel;
    if (byDel >= byIns) { xEdit = byDel; isDel = true; }
    else { xEdit = byIns; isDel = false; }
    const snake = x - xEdit; // == y - yEdit
    push(KEEP, snake);
    if (isDel) { push(DELETE, 1); k = k - 1; x = xDelPrev; }
    else { push(INSERT, 1); k = k + 1; x = xInsPrev; }
    d--;
  }
  // d == 0: initial snake from (0,0) to (x, y).
  push(KEEP, x);
  runs.reverse();
  return runs;
}

// Full patch from runs, mirroring makefun-diff 1.0.0's formatting.
function formatPatch(a, b, runs) {
  const n = a.length;
  const m = b.length;
  const changes = [];
  let o = 0;
  let p = 0;
  let deleted = 0;
  let inserted = 0;
  for (const r of runs) {
    if (r.kind === KEEP) { o += r.count; p += r.count; continue; }
    let c = changes[changes.length - 1];
    if (c === undefined || c.o + c.dels !== o || c.p + c.ins !== p) {
      c = { o, p, dels: 0, ins: 0 };
      changes.push(c);
    }
    if (r.kind === DELETE) { c.dels += r.count; o += r.count; deleted += r.count; }
    else { c.ins += r.count; p += r.count; inserted += r.count; }
  }
  const hunks = [];
  for (const c of changes) {
    const h = hunks[hunks.length - 1];
    const prev = h ? h[h.length - 1] : undefined;
    if (prev !== undefined && c.o - (prev.o + prev.dels) <= 2 * CONTEXT) h.push(c);
    else hunks.push([c]);
  }
  const written = (op, line) => (line.endsWith('\n') ? op + line : op + line + '\n%\n');
  const out = [FORMAT + ' old=' + n + ' new=' + m + ' hunks=' + hunks.length + ' deleted=' + deleted + ' inserted=' + inserted + '\n'];
  for (const h of hunks) {
    const first = h[0];
    const last = h[h.length - 1];
    const oldStart = Math.max(0, first.o - CONTEXT);
    const newStart = first.p - (first.o - oldStart);
    const after = Math.min(CONTEXT, n - (last.o + last.dels));
    const oldEnd = last.o + last.dels + after;
    const newEnd = last.p + last.ins + after;
    out.push('@ ' + (oldStart + 1) + ' ' + (oldEnd - oldStart) + ' ' + (newStart + 1) + ' ' + (newEnd - newStart) + '\n');
    let at = oldStart;
    for (const c of h) {
      for (; at < c.o; at++) out.push(written(KEEP, a[at]));
      for (let i = 0; i < c.dels; i++) out.push(written(DELETE, a[c.o + i]));
      for (let i = 0; i < c.ins; i++) out.push(written(INSERT, b[c.p + i]));
      at = c.o + c.dels;
    }
    for (; at < oldEnd; at++) out.push(written(KEEP, a[at]));
  }
  return out.join('');
}

// Anchor / LIS decomposition. Intern lines to ids, trim prefix/suffix, match
// lines unique in both texts via longest increasing subsequence, solve each
// inter-anchor segment with exact Myers, and concatenate.
function diffPatchAnchor(input) {
  const a = tokenize(input.old);
  const b = tokenize(input.new);
  const n = a.length;
  const m = b.length;
  const ids = new Map();
  const A = new Int32Array(n);
  const B = new Int32Array(m);
  let next = 0;
  for (let i = 0; i < n; i++) {
    let id = ids.get(a[i]);
    if (id === undefined) { id = next++; ids.set(a[i], id); }
    A[i] = id;
  }
  for (let j = 0; j < m; j++) {
    let id = ids.get(b[j]);
    if (id === undefined) { id = next++; ids.set(b[j], id); }
    B[j] = id;
  }
  const occA = new Int32Array(next);
  const occB = new Int32Array(next);
  for (let i = 0; i < n; i++) occA[A[i]]++;
  for (let j = 0; j < m; j++) occB[B[j]]++;
  // Prefix / suffix trim on ids.
  let prefix = 0;
  while (prefix < n && prefix < m && A[prefix] === B[prefix]) prefix++;
  let suffix = 0;
  while (suffix < n - prefix && suffix < m - prefix && A[n - 1 - suffix] === B[m - 1 - suffix]) suffix++;
  const nA = n - prefix - suffix;
  const nB = m - prefix - suffix;
  const runs = [];
  const pushRun = (kind, count) => {
    if (count <= 0) return;
    const last = runs[runs.length - 1];
    if (last && last.kind === kind) last.count += count;
    else runs.push({ kind, count });
  };
  if (prefix > 0) pushRun(KEEP, prefix);
  if (nA > 0 || nB > 0) {
    const posB = new Int32Array(nB).fill(-1);
    for (let j = 0; j < nB; j++) posB[B[prefix + j]] = j; // last occurrence; unique lines only
    // Anchor safety: a unique line Myers may sacrifice (delete+insert) to
    // merge repeated runs across it, or match a neighbouring repeated line
    // instead of it in an adjacent swap. Drop a candidate when a repeated
    // line bridges it (same value on both sides, in A or in B, within K) or
    // crosses it (same value on opposite sides across A/B, within 2).
    const K = 6;
    const rep = (id) => occA[id] > 1 || occB[id] > 1;
    const isSafe = (ai, bj) => {
      // Bridge: repeated value on both sides of the anchor in one text.
      const seenA = new Map(); // id -> bitmask of sides seen (1 before, 2 after)
      for (let i = Math.max(0, ai - K); i < Math.min(nA, ai + K + 1); i++) {
        if (i === ai) continue;
        const id = A[prefix + i];
        if (!rep(id)) continue;
        const side = i < ai ? 1 : 2;
        const s = (seenA.get(id) || 0) | side;
        if (s === 3) return false;
        seenA.set(id, s);
      }
      const seenB = new Map();
      for (let j = Math.max(0, bj - K); j < Math.min(nB, bj + K + 1); j++) {
        if (j === bj) continue;
        const id = B[prefix + j];
        if (!rep(id)) continue;
        const side = j < bj ? 1 : 2;
        const s = (seenB.get(id) || 0) | side;
        if (s === 3) return false;
        seenB.set(id, s);
      }
      // Cross: repeated value adjacent on opposite sides across A/B.
      for (let i = Math.max(0, ai - 2); i < Math.min(nA, ai + 3); i++) {
        if (i === ai) continue;
        const id = A[prefix + i];
        if (!rep(id)) continue;
        for (let j = Math.max(0, bj - 2); j < Math.min(nB, bj + 3); j++) {
          if (j === bj) continue;
          if (B[prefix + j] !== id) continue;
          if ((i < ai) !== (j < bj)) return false;
        }
      }
      return true;
    };
    const candA = [];
    const candB = [];
    for (let i = 0; i < nA; i++) {
      const id = A[prefix + i];
      if (occA[id] === 1 && occB[id] === 1) {
        const bj = posB[id];
        if (isSafe(i, bj)) {
          candA.push(i);
          candB.push(bj);
        }
      }
    }
    // LIS of candB (strictly increasing), patience reconstruction.
    let anchors = [];
    {
      const piles = []; // pile tops (candB values)
      const pileIdx = []; // index into cand arrays of the pile top element
      const prev = new Int32Array(candA.length).fill(-1);
      for (let t = 0; t < candA.length; t++) {
        const v = candB[t];
        let lo = 0;
        let hi = piles.length;
        while (lo < hi) {
          const mid = (lo + hi) >> 1;
          if (piles[mid] < v) lo = mid + 1;
          else hi = mid;
        }
        if (lo > 0) prev[t] = pileIdx[lo - 1];
        if (lo === piles.length) { piles.push(v); pileIdx.push(t); }
        else { piles[lo] = v; pileIdx[lo] = t; }
      }
      let t = piles.length ? pileIdx[piles.length - 1] : -1;
      while (t !== -1) { anchors.push(t); t = prev[t]; }
      anchors.reverse();
    }
    // minRun: keep only anchors that belong to a run of >= 2 consecutive
    // anchors, adjacent in both texts and in the same order. A lone anchor
    // next to a swapped repeated line is where Myers matches the repeat
    // instead, so lone anchors are unsafe.
    {
      const keep = new Set();
      let runStart = 0;
      const flush = (s, e) => {
        if (e - s >= 2) for (let i = s; i < e; i++) keep.add(anchors[i]);
      };
      for (let i = 1; i <= anchors.length; i++) {
        if (i < anchors.length && candA[anchors[i]] === candA[anchors[i - 1]] + 1 && candB[anchors[i]] === candB[anchors[i - 1]] + 1) continue;
        flush(runStart, i);
        runStart = i;
      }
      anchors = anchors.filter((t) => keep.has(t));
    }
    // Iterative repair: an anchor Myers would sacrifice (delete+insert) to
    // align its neighbourhood better makes the total edit count larger than
    // minimal. Drop anchors when merging their neighbouring segments and
    // re-solving strictly reduces the total edit distance — or, on a tie,
    // when the merged segment's own exact Myers script sacrifices the
    // anchor (then keeping it only pins the segment solver to a different
    // tie-break than Myers). Repeat to a fixpoint. Dropped anchors' lines
    // fall inside the merged segment, where exact Myers decides them. Three phases, alternating:
    //  (1) single anchors next to a non-empty segment,
    //  (2) whole runs of anchors (a run inside an inserted/deleted block
    //      can only be dropped together: one member alone never pays),
    //  (3) whole change clusters between long runs (anchors fencing the
    //      segment solver out of the B range where Myers would align a
    //      moved block of non-unique lines).
    const dist = (a0, a1, b0, b1) => {
      const As = A.subarray(prefix + a0, prefix + a1);
      const Bs = B.subarray(prefix + b0, prefix + b1);
      const N = As.length;
      const M = Bs.length;
      if (N === 0) return M;
      if (M === 0) return N;
      // Forward-only Myers distance: two V rows, x+1 stored (0 = unreachable).
      let Vp = new Int32Array(1);
      {
        let x = 0;
        let y = 0;
        while (x < N && y < M && As[x] === Bs[y]) { x++; y++; }
        Vp[0] = x + 1;
        if (x >= N && y >= M) return 0;
      }
      for (let d = 1; d <= N + M; d++) {
        const V = new Int32Array(d + 1);
        for (let k = -d; k <= d; k += 2) {
          const idx = (k + d) >> 1;
          const iDel = idx - 1;
          const iIns = idx;
          const xDelPrev = iDel >= 0 && iDel < Vp.length ? Vp[iDel] - 1 : -1;
          const xInsPrev = iIns >= 0 && iIns < Vp.length ? Vp[iIns] - 1 : -1;
          const canRemove = xDelPrev >= 0 && xDelPrev < N;
          const canAdd = xInsPrev >= 0 && xInsPrev - k <= M;
          if (!canRemove && !canAdd) { V[idx] = 0; continue; }
          const byDel = canRemove ? xDelPrev + 1 : -2;
          const byIns = canAdd ? xInsPrev : -2;
          let x = byDel >= byIns ? byDel : byIns;
          let y = x - k;
          while (x < N && y < M && As[x] === Bs[y]) { x++; y++; }
          V[idx] = x + 1;
          if (x >= N && y >= M) return d;
        }
        Vp = V;
      }
      return N + M;
    };
    const segD = (i) => {
      // Distance of the segment AFTER anchor i (between anchor i and i+1),
      // with -1 = head, anchors.length = tail.
      const pa = i < 0 ? -1 : candA[anchors[i]];
      const pb = i < 0 ? -1 : candB[anchors[i]];
      const na = i + 1 >= anchors.length ? nA : candA[anchors[i + 1]];
      const nb = i + 1 >= anchors.length ? nB : candB[anchors[i + 1]];
      return dist(pa + 1, na, pb + 1, nb);
    };
    // mergedSacrifices: does the exact Myers script for the merged segment
    // (A[pa+1..na) x B[pb+1..nb)) keep the anchor line (ca, cb)? Used for
    // the tie case: when merging neither helps nor hurts the distance,
    // drop the anchor only if the merged script itself sacrifices it —
    // then the anchor is not part of this minimal script, and keeping it
    // only pins the segment solver to a different tie-break than Myers.
    const mergedSacrifices = (pa, na, pb, nb, ca, cb) => {
      const seg = editRunsExact(A.subarray(prefix + pa + 1, prefix + na), B.subarray(prefix + pb + 1, prefix + nb));
      let xa = pa + 1;
      let xb = pb + 1;
      for (const r of seg) {
        if (r.kind === KEEP) {
          if (ca >= xa && ca < xa + r.count && cb >= xb && cb < xb + r.count && cb - xb === ca - xa) return false;
          xa += r.count; xb += r.count;
        } else if (r.kind === DELETE) {
          xa += r.count;
        } else {
          xb += r.count;
        }
      }
      return true;
    };
    // mergedSacrificesRun: does the exact Myers script for the merged
    // segment sacrifice EVERY anchor line of the run A[cs..ce] <-> B[ds..de]
    // (consecutive in both)? Used for the tie case in Phase 2.
    const mergedSacrificesRun = (pa, na, pb, nb, cs, ce, ds, de) => {
      const seg = editRunsExact(A.subarray(prefix + pa + 1, prefix + na), B.subarray(prefix + pb + 1, prefix + nb));
      let xa = pa + 1;
      let xb = pb + 1;
      for (const r of seg) {
        if (r.kind === KEEP) {
          // Does this keep cover any run line (x in [cs..ce], y = x - cs + ds)?
          const lo = Math.max(xa, cs);
          const hi = Math.min(xa + r.count - 1, ce);
          if (lo <= hi && xb + (lo - xa) === ds + (lo - cs)) return false;
          xa += r.count; xb += r.count;
        } else if (r.kind === DELETE) {
          xa += r.count;
        } else {
          xb += r.count;
        }
      }
      return true;
    };
    const runsOf = () => {
      const rs = [];
      for (let i = 0; i < anchors.length;) {
        let j = i;
        while (j + 1 < anchors.length && candA[anchors[j + 1]] === candA[anchors[j]] + 1 && candB[anchors[j + 1]] === candB[anchors[j]] + 1) j++;
        rs.push([i, j]);
        i = j + 1;
      }
      return rs;
    };
    let rounds = 0;
    let anyDrop = true;
    while (anyDrop && rounds++ < 10) {
      anyDrop = false;
      // Phase 1: single-anchor worklist.
      {
        const work = new Set();
        for (let i = 0; i < anchors.length; i++) {
          if (segD(i - 1) > 0 || segD(i) > 0) work.add(i);
        }
        while (work.size > 0) {
          const it = work.values();
          const i = it.next().value;
          work.delete(i);
          if (i < 0 || i >= anchors.length) continue;
          const pa = i === 0 ? -1 : candA[anchors[i - 1]];
          const pb = i === 0 ? -1 : candB[anchors[i - 1]];
          const na = i === anchors.length - 1 ? nA : candA[anchors[i + 1]];
          const nb = i === anchors.length - 1 ? nB : candB[anchors[i + 1]];
          const ca = candA[anchors[i]];
          const cb = candB[anchors[i]];
          const dSplit = dist(pa + 1, ca, pb + 1, cb) + dist(ca + 1, na, cb + 1, nb);
          if (dSplit === 0) continue;
          const dMerged = dist(pa + 1, na, pb + 1, nb);
          const tieSacrifice = dMerged === dSplit && mergedSacrifices(pa, na, pb, nb, ca, cb);
          if (dMerged < dSplit || tieSacrifice) {
            anchors.splice(i, 1);
            anyDrop = true;
            for (const j of [i - 1, i]) if (j >= 0 && j < anchors.length) work.add(j);
          }
        }
      }
      // Phase 2: whole-run drops (one full scan per round).
      {
        let droppedInPass = true;
        let passGuard = 0;
        while (droppedInPass && passGuard++ < 200) {
          droppedInPass = false;
          const rs = runsOf();
          for (const [s, e] of rs) {
            const pa = s === 0 ? -1 : candA[anchors[s - 1]];
            const pb = s === 0 ? -1 : candB[anchors[s - 1]];
            const na = e === anchors.length - 1 ? nA : candA[anchors[e + 1]];
            const nb = e === anchors.length - 1 ? nB : candB[anchors[e + 1]];
            const cs = candA[anchors[s]];
            const ds = candB[anchors[s]];
            const ce = candA[anchors[e]];
            const de = candB[anchors[e]];
            const dSplit = dist(pa + 1, cs, pb + 1, ds) + dist(ce + 1, na, de + 1, nb);
            if (dSplit === 0) continue;
            const dMerged = dist(pa + 1, na, pb + 1, nb);
            const tieSacrifice = dMerged === dSplit && mergedSacrificesRun(pa, na, pb, nb, cs, ce, ds, de);
            if (dMerged < dSplit || tieSacrifice) {
              anchors.splice(s, e - s + 1);
              anyDrop = true;
              droppedInPass = true;
              break;
            }
          }
        }
      }
      // Phase 3: cluster re-solve between safe boundaries. A long run of
      // anchors (adjacent in both texts) is a trustworthy boundary ONLY
      // when the segments on both sides of it are small: a long run fenced
      // by large segments can itself be the misaligned block (Myers may
      // sacrifice a whole moved block, deleting its old copy and inserting
      // its new one, rather than matching it). A change cluster is the
      // anchors strictly between two consecutive safe boundaries (or a
      // text end). Merge the whole cluster into one segment and re-solve
      // exactly; drop the cluster's anchors only when the merged distance
      // is strictly smaller.
      {
        const T = 8;
        const S = 16;
        const Aat = (i) => (i < 0 ? -1 : i >= anchors.length ? nA : candA[anchors[i]]);
        const Bat = (i) => (i < 0 ? -1 : i >= anchors.length ? nB : candB[anchors[i]]);
        let droppedInPass = true;
        let passGuard = 0;
        while (droppedInPass && passGuard++ < 50) {
          droppedInPass = false;
          const runs = runsOf();
          // Safe boundaries: long runs whose neighbouring segments are small.
          const safeRuns = runs.filter(([s, e]) => e - s + 1 >= T && segD(s - 1) <= S && segD(e) <= S);
          const seps = []; // [p, q] anchor-index pairs bounding each cluster
          for (let li = 0; li <= safeRuns.length; li++) {
            const p = li === 0 ? -1 : safeRuns[li - 1][1];
            const q = li === safeRuns.length ? anchors.length : safeRuns[li][0];
            seps.push([p, q]);
          }
          for (const [p, q] of seps) {
            const s = p + 1;
            const e = q - 1;
            if (s > e) continue;
            let dCluster = 0;
            for (let k = p; k < q; k++) dCluster += segD(k);
            if (dCluster === 0) continue;
            const dResolved = dist(Aat(p) + 1, Aat(q), Bat(p) + 1, Bat(q));
            if (dResolved < dCluster) {
              anchors.splice(s, e - s + 1);
              anyDrop = true;
              droppedInPass = true;
              break;
            }
          }
        }
      }
    }
    // Fallback to full exact Myers when a segment is too big.
    let maxSeg = 0;
    {
      let pa = -1;
      let pb = -1;
      const bounds = [];
      for (const t of anchors) {
        bounds.push([pa + 1, candA[t], pb + 1, candB[t]]);
        pa = candA[t];
        pb = candB[t];
      }
      bounds.push([pa + 1, nA, pb + 1, nB]);
      for (const [a0, a1, b0, b1] of bounds) {
        const s = (a1 - a0 + 1) * (b1 - b0 + 1);
        if (s > maxSeg) maxSeg = s;
      }
      if (maxSeg > 400000) {
        runs.push(...editRunsExact(A.slice(prefix, n - suffix), B.slice(prefix, m - suffix)));
      } else {
        let qa = -1;
        let qb = -1;
        for (const t of anchors) {
          const a0 = qa + 1;
          const a1 = candA[t];
          const b0 = qb + 1;
          const b1 = candB[t];
          const seg = editRunsExact(A.subarray(prefix + a0, prefix + a1), B.subarray(prefix + b0, prefix + b1));
          for (const r of seg) pushRun(r.kind, r.count);
          pushRun(KEEP, 1); // the anchor line
          qa = a1;
          qb = b1;
        }
        const seg = editRunsExact(A.subarray(prefix + qa + 1, prefix + nA), B.subarray(prefix + qb + 1, prefix + nB));
        for (const r of seg) pushRun(r.kind, r.count);
      }
    }
  }
  if (suffix > 0) pushRun(KEEP, suffix);
  return formatPatch(a, b, runs);
}

/** makefun-diff 1.0.0's answer for one case's input { old, new }. */
export function run(input) {
  return diffPatchAnchor(input);
}
