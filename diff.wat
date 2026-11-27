;; diff.wasm — zero-copy WebAssembly diff for diff-speed-01-run-20261126.
;; Hand-written WAT (assembled with wabt wat2wasm). Implements the validated
;; anchor/LIS + repair algorithm exactly as solve.js does, but over the raw
;; cases.json bytes: lines are slices of the raw JSON (JSON.stringify's
;; escaping is injective, so raw-byte equality == unescaped equality), so
;; there is no unescape pass and no string allocation. Only lines actually
;; emitted into a patch are unescaped, at format time.
;;
;; Memory layout (set up by diffAll):
;;   [0, jsonLen)            input JSON (copied in by main.ts)
;;   [jsonLen, sbase)        persistent bump (patches + results table)
;;   [sbase, memEnd)         scratch, reset per case
;; sbase = jsonLen + 8MB. main.ts grows memory to jsonLen + 32MB.
;; diffAll returns the results-table pointer, or 0 on any error (the caller
;; then falls back to solve.js). The module never grows memory itself, so
;; the caller's views stay valid.
(module
  (memory (export "memory") 1)

  (global $pheap (mut i32) (i32.const 0))
  (global $sbase (mut i32) (i32.const 0))
  (global $sheap (mut i32) (i32.const 0))
  (global $memEnd (mut i32) (i32.const 0))
  (global $err (mut i32) (i32.const 0))

  ;; ---- allocation -------------------------------------------------------
  ;; Persistent bump allocation (patches, results table). Returns 0 on OOM.
  (func $palloc (param $n i32) (result i32)
    (local $p i32)
    (local.set $p (i32.and (i32.add (global.get $pheap) (i32.const 7)) (i32.const -8)))
    (if (i32.gt_u (i32.add (local.get $p) (local.get $n)) (global.get $sbase))
      (then (global.set $err (i32.const 1)) (return (i32.const 0))))
    (global.set $pheap (i32.add (local.get $p) (local.get $n)))
    (local.get $p))
  ;; Scratch bump allocation (reset per case). Returns 0 on OOM.
  (func $salloc (param $n i32) (result i32)
    (local $p i32)
    (local.set $p (i32.and (i32.add (global.get $sheap) (i32.const 7)) (i32.const -8)))
    (if (i32.gt_u (i32.add (local.get $p) (local.get $n)) (global.get $memEnd))
      (then (global.set $err (i32.const 1)) (return (i32.const 0))))
    (global.set $sheap (i32.add (local.get $p) (local.get $n)))
    (local.get $p))
  (func $sreset
    (global.set $sheap (global.get $sbase)))

  ;; ---- byte helpers -----------------------------------------------------
  (func $memcpy (param $dst i32) (param $src i32) (param $n i32)
    (local $i i32)
    (local.set $i (i32.const 0))
    (block $done
      (loop $l
        (br_if $done (i32.ge_u (local.get $i) (local.get $n)))
        (i32.store8 (i32.add (local.get $dst) (local.get $i))
          (i32.load8_u (i32.add (local.get $src) (local.get $i))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $l))))
  ;; memcmp: 0 if equal, nonzero otherwise.
  (func $memcmp (param $a i32) (param $b i32) (param $n i32) (result i32)
    (local $i i32)
    (local.set $i (i32.const 0))
    (block $done
      (loop $l
        (br_if $done (i32.ge_u (local.get $i) (local.get $n)))
        (if (i32.ne (i32.load8_u (i32.add (local.get $a) (local.get $i)))
                    (i32.load8_u (i32.add (local.get $b) (local.get $i))))
          (then (return (i32.const 1))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $l)))
    (i32.const 0))
  ;; Write an unsigned 32-bit integer as decimal ASCII. Returns new dst.
  (func $writeU32 (param $dst i32) (param $v i32) (result i32)
    (local $tmp i32) (local $d i32) (local $n i32) (local $i i32)
    (local.set $tmp (call $salloc (i32.const 16)))
    (if (i32.eqz (local.get $tmp)) (then (return (local.get $dst))))
    (local.set $n (i32.const 0))
    (if (i32.eqz (local.get $v))
      (then (i32.store8 (local.get $dst) (i32.const 48)) (return (i32.add (local.get $dst) (i32.const 1)))))
    (block $b1
      (loop $l1
        (br_if $b1 (i32.eqz (local.get $v)))
        (local.set $d (i32.rem_u (local.get $v) (i32.const 10)))
        (i32.store8 (i32.add (local.get $tmp) (local.get $n)) (i32.add (local.get $d) (i32.const 48)))
        (local.set $n (i32.add (local.get $n) (i32.const 1)))
        (local.set $v (i32.div_u (local.get $v) (i32.const 10)))
        (br $l1)))
    (local.set $i (i32.const 0))
    (block $b2
      (loop $l2
        (br_if $b2 (i32.ge_u (local.get $i) (local.get $n)))
        (i32.store8 (i32.add (local.get $dst) (local.get $i))
          (i32.load8_u (i32.add (local.get $tmp)
            (i32.sub (i32.sub (local.get $n) (i32.const 1)) (local.get $i)))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $l2)))
    (i32.add (local.get $dst) (local.get $n)))

  ;; ---- hashing ----------------------------------------------------------
  ;; 64-bit FxHash-style hash over bytes, 8 bytes at a time. Returned as i32
  ;; (low 32 bits); collisions are resolved by memcmp, so any decent hash
  ;; works — this one is just fast.
  (func $hash64 (param $p i32) (param $n i32) (result i32)
    (local $h i64) (local $i i32) (local $c i64)
    (local.set $h (i64.const 0x51_7c_c1_b7_27_22_0a_95))
    (local.set $i (i32.const 0))
    (block $done
      (loop $l
        (br_if $done (i32.gt_u (i32.add (local.get $i) (i32.const 8)) (local.get $n)))
        (local.set $c (i64.load (i32.add (local.get $p) (local.get $i))))
        (local.set $h (i64.mul
          (i64.xor (i64.rotl (local.get $h) (i64.const 5)) (local.get $c))
          (i64.const 0x51_7c_c1_b7_27_22_0a_95)))
        (local.set $i (i32.add (local.get $i) (i32.const 8)))
        (br $l)))
    ;; Tail: up to 7 bytes, folded in one at a time.
    (block $tdone
      (loop $tl
        (br_if $tdone (i32.ge_u (local.get $i) (local.get $n)))
        (local.set $h (i64.mul
          (i64.xor (i64.rotl (local.get $h) (i64.const 5))
            (i64.extend_i32_u (i32.load8_u (i32.add (local.get $p) (local.get $i)))))
          (i64.const 0x51_7c_c1_b7_27_22_0a_95)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $tl)))
    ;; Mix in the length so "a" and "a\0" differ (and short lines spread).
    (local.set $h (i64.mul
      (i64.xor (local.get $h) (i64.extend_i32_u (local.get $n)))
      (i64.const 0x51_7c_c1_b7_27_22_0a_95)))
    (i32.wrap_i64 (local.get $h)))

  ;; ---- SWAR scanning ----------------------------------------------------
  ;; Find the first byte equal to $b in [p, end). Returns position or -1.
  ;; Scans 8 bytes at a time with the zero-byte SWAR trick.
  (func $findByte (param $p i32) (param $end i32) (param $b i32) (result i32)
    (local $pat i64) (local $v i64) (local $x i64) (local $has i64)
    (local $i i32) (local $j i32)
    (local.set $pat (i64.mul (i64.extend_i32_u (local.get $b))
      (i64.const 0x0101010101010101)))
    (local.set $i (local.get $p))
    (block $out
      (loop $swar
        (br_if $out (i32.gt_u (i32.add (local.get $i) (i32.const 8)) (local.get $end)))
        (local.set $v (i64.load (local.get $i)))
        (local.set $x (i64.xor (local.get $v) (local.get $pat)))
        (local.set $has (i64.and (i64.and
          (i64.sub (local.get $x) (i64.const 0x0101010101010101))
          (i64.xor (local.get $x) (i64.const -1)))
          (i64.const 0x8080808080808080)))
        (if (i64.ne (local.get $has) (i64.const 0))
          (then (return (i32.add (local.get $i)
            (i32.div_u (i32.wrap_i64 (i64.ctz (local.get $has))) (i32.const 8))))))
        (local.set $i (i32.add (local.get $i) (i32.const 8)))
        (br $swar)))
    (local.set $j (local.get $i))
    (block $done2
      (loop $byte
        (br_if $done2 (i32.ge_u (local.get $j) (local.get $end)))
        (if (i32.eq (i32.load8_u (local.get $j)) (local.get $b))
          (then (return (local.get $j))))
        (local.set $j (i32.add (local.get $j) (i32.const 1)))
        (br $byte)))
    (i32.const -1))
  ;; Find the first byte equal to $b1 or $b2 in [p, end). Returns pos or -1.
  (func $findByte2 (param $p i32) (param $end i32) (param $b1 i32) (param $b2 i32) (result i32)
    (local $pat1 i64) (local $pat2 i64) (local $v i64)
    (local $x1 i64) (local $x2 i64) (local $has i64)
    (local $i i32) (local $j i32) (local $c i32)
    (local.set $pat1 (i64.mul (i64.extend_i32_u (local.get $b1))
      (i64.const 0x0101010101010101)))
    (local.set $pat2 (i64.mul (i64.extend_i32_u (local.get $b2))
      (i64.const 0x0101010101010101)))
    (local.set $i (local.get $p))
    (block $out
      (loop $swar
        (br_if $out (i32.gt_u (i32.add (local.get $i) (i32.const 8)) (local.get $end)))
        (local.set $v (i64.load (local.get $i)))
        (local.set $x1 (i64.xor (local.get $v) (local.get $pat1)))
        (local.set $x2 (i64.xor (local.get $v) (local.get $pat2)))
        (local.set $has (i64.or
          (i64.and (i64.and (i64.sub (local.get $x1) (i64.const 0x0101010101010101))
            (i64.xor (local.get $x1) (i64.const -1))) (i64.const 0x8080808080808080))
          (i64.and (i64.and (i64.sub (local.get $x2) (i64.const 0x0101010101010101))
            (i64.xor (local.get $x2) (i64.const -1))) (i64.const 0x8080808080808080))))
        (if (i64.ne (local.get $has) (i64.const 0))
          (then (return (i32.add (local.get $i)
            (i32.div_u (i32.wrap_i64 (i64.ctz (local.get $has))) (i32.const 8))))))
        (local.set $i (i32.add (local.get $i) (i32.const 8)))
        (br $swar)))
    (local.set $j (local.get $i))
    (block $done2
      (loop $byte
        (br_if $done2 (i32.ge_u (local.get $j) (local.get $end)))
        (local.set $c (i32.load8_u (local.get $j)))
        (if (i32.or (i32.eq (local.get $c) (local.get $b1)) (i32.eq (local.get $c) (local.get $b2)))
          (then (return (local.get $j))))
        (local.set $j (i32.add (local.get $j) (i32.const 1)))
        (br $byte)))
    (i32.const -1))

  ;; ---- JSON string helpers ------------------------------------------------
  ;; Find the closing quote of a JSON string whose content starts at $p.
  ;; Skips \-escapes (each escape is 2 bytes). Returns the position of the
  ;; closing quote, or -1 if none.
  (func $stringEnd (param $p i32) (param $end i32) (result i32)
    (local $pos i32) (local $q i32)
    (local.set $pos (local.get $p))
    (block $done
      (loop $l
        (local.set $q (call $findByte2 (local.get $pos) (local.get $end)
          (i32.const 0x22) (i32.const 0x5C)))
        (br_if $done (i32.eq (local.get $q) (i32.const -1)))
        (if (i32.eq (i32.load8_u (local.get $q)) (i32.const 0x22))
          (then (return (local.get $q)))
          (else (local.set $pos (i32.add (local.get $q) (i32.const 2)))))
        (br $l)))
    (i32.const -1))
  ;; Hex digit value, or -1.
  (func $hexVal (param $c i32) (result i32)
    (if (i32.and (i32.ge_u (local.get $c) (i32.const 48)) (i32.le_u (local.get $c) (i32.const 57)))
      (then (return (i32.sub (local.get $c) (i32.const 48)))))
    (if (i32.and (i32.ge_u (local.get $c) (i32.const 97)) (i32.le_u (local.get $c) (i32.const 102)))
      (then (return (i32.sub (local.get $c) (i32.const 87)))))
    (if (i32.and (i32.ge_u (local.get $c) (i32.const 65)) (i32.le_u (local.get $c) (i32.const 70)))
      (then (return (i32.sub (local.get $c) (i32.const 55)))))
    (i32.const -1))
  ;; Copy [src, src+len) to dst, resolving JSON escapes. Returns new dst.
  ;; Handles \" \\ \/ \b \f \n \r \t and \uXXXX (with surrogate pairs).
  ;; A malformed escape stops the copy (the input is valid JSON, so this
  ;; does not happen in practice).
  (func $unescape (param $dst i32) (param $src i32) (param $len i32) (result i32)
    (local $i i32) (local $o i32) (local $c i32) (local $e i32)
    (local $cp i32) (local $cp2 i32) (local $h i32) (local $k i32)
    (local.set $i (i32.const 0))
    (local.set $o (local.get $dst))
    (block $done
      (loop $l
        (br_if $done (i32.ge_u (local.get $i) (local.get $len)))
        (local.set $c (i32.load8_u (i32.add (local.get $src) (local.get $i))))
        (if (i32.ne (local.get $c) (i32.const 0x5C))
          (then
            (i32.store8 (local.get $o) (local.get $c))
            (local.set $o (i32.add (local.get $o) (i32.const 1)))
            (local.set $i (i32.add (local.get $i) (i32.const 1))))
          (else
            (local.set $i (i32.add (local.get $i) (i32.const 1)))
            (br_if $done (i32.ge_u (local.get $i) (local.get $len)))
            (local.set $e (i32.load8_u (i32.add (local.get $src) (local.get $i))))
            (local.set $i (i32.add (local.get $i) (i32.const 1)))
            (block $esc
              (if (i32.eq (local.get $e) (i32.const 0x6E))
                (then (i32.store8 (local.get $o) (i32.const 10))
                  (local.set $o (i32.add (local.get $o) (i32.const 1))) (br $esc)))
              (if (i32.eq (local.get $e) (i32.const 0x72))
                (then (i32.store8 (local.get $o) (i32.const 13))
                  (local.set $o (i32.add (local.get $o) (i32.const 1))) (br $esc)))
              (if (i32.eq (local.get $e) (i32.const 0x74))
                (then (i32.store8 (local.get $o) (i32.const 9))
                  (local.set $o (i32.add (local.get $o) (i32.const 1))) (br $esc)))
              (if (i32.eq (local.get $e) (i32.const 0x62))
                (then (i32.store8 (local.get $o) (i32.const 8))
                  (local.set $o (i32.add (local.get $o) (i32.const 1))) (br $esc)))
              (if (i32.eq (local.get $e) (i32.const 0x66))
                (then (i32.store8 (local.get $o) (i32.const 12))
                  (local.set $o (i32.add (local.get $o) (i32.const 1))) (br $esc)))
              (if (i32.eq (local.get $e) (i32.const 0x5C))
                (then (i32.store8 (local.get $o) (i32.const 0x5C))
                  (local.set $o (i32.add (local.get $o) (i32.const 1))) (br $esc)))
              (if (i32.eq (local.get $e) (i32.const 0x22))
                (then (i32.store8 (local.get $o) (i32.const 0x22))
                  (local.set $o (i32.add (local.get $o) (i32.const 1))) (br $esc)))
              (if (i32.eq (local.get $e) (i32.const 0x2F))
                (then (i32.store8 (local.get $o) (i32.const 0x2F))
                  (local.set $o (i32.add (local.get $o) (i32.const 1))) (br $esc)))
              (if (i32.eq (local.get $e) (i32.const 0x75))
                (then
                  (local.set $cp (i32.const 0))
                  (local.set $k (i32.const 0))
                  (block $hexdone
                    (loop $hex
                      (br_if $hexdone (i32.ge_u (local.get $k) (i32.const 4)))
                      (br_if $hexdone (i32.ge_u (local.get $i) (local.get $len)))
                      (local.set $h (call $hexVal
                        (i32.load8_u (i32.add (local.get $src) (local.get $i)))))
                      (br_if $hexdone (i32.eq (local.get $h) (i32.const -1)))
                      (local.set $cp (i32.or (i32.shl (local.get $cp) (i32.const 4)) (local.get $h)))
                      (local.set $i (i32.add (local.get $i) (i32.const 1)))
                      (local.set $k (i32.add (local.get $k) (i32.const 1)))
                      (br $hex)))
                  (if (i32.and (i32.ge_u (local.get $cp) (i32.const 0xD800))
                               (i32.le_u (local.get $cp) (i32.const 0xDBFF)))
                    (then
                      (if (i32.and
                            (i32.and (i32.le_u (i32.add (local.get $i) (i32.const 6)) (local.get $len))
                                     (i32.eq (i32.load8_u (i32.add (local.get $src) (local.get $i))) (i32.const 0x5C)))
                            (i32.eq (i32.load8_u (i32.add (local.get $src) (i32.add (local.get $i) (i32.const 1)))) (i32.const 0x75)))
                        (then
                          (local.set $cp2 (i32.const 0))
                          (local.set $k (i32.const 0))
                          (local.set $i (i32.add (local.get $i) (i32.const 2)))
                          (block $hexdone2
                            (loop $hex2
                              (br_if $hexdone2 (i32.ge_u (local.get $k) (i32.const 4)))
                              (local.set $h (call $hexVal
                                (i32.load8_u (i32.add (local.get $src) (local.get $i)))))
                              (br_if $hexdone2 (i32.eq (local.get $h) (i32.const -1)))
                              (local.set $cp2 (i32.or (i32.shl (local.get $cp2) (i32.const 4)) (local.get $h)))
                              (local.set $i (i32.add (local.get $i) (i32.const 1)))
                              (local.set $k (i32.add (local.get $k) (i32.const 1)))
                              (br $hex2)))
                          (if (i32.and (i32.eq (local.get $k) (i32.const 4))
                                       (i32.and (i32.ge_u (local.get $cp2) (i32.const 0xDC00))
                                                (i32.le_u (local.get $cp2) (i32.const 0xDFFF))))
                            (then
                              (local.set $cp (i32.add (i32.const 0x10000)
                                (i32.add (i32.shl (i32.sub (local.get $cp) (i32.const 0xD800)) (i32.const 10))
                                  (i32.sub (local.get $cp2) (i32.const 0xDC00)))))))))))
                  (if (i32.lt_u (local.get $cp) (i32.const 0x80))
                    (then (i32.store8 (local.get $o) (local.get $cp))
                      (local.set $o (i32.add (local.get $o) (i32.const 1))))
                    (else
                      (if (i32.lt_u (local.get $cp) (i32.const 0x800))
                        (then
                          (i32.store8 (local.get $o) (i32.or (i32.const 0xC0) (i32.shr_u (local.get $cp) (i32.const 6))))
                          (i32.store8 (i32.add (local.get $o) (i32.const 1))
                            (i32.or (i32.const 0x80) (i32.and (local.get $cp) (i32.const 0x3F))))
                          (local.set $o (i32.add (local.get $o) (i32.const 2))))
                        (else
                          (if (i32.lt_u (local.get $cp) (i32.const 0x10000))
                            (then
                              (i32.store8 (local.get $o) (i32.or (i32.const 0xE0) (i32.shr_u (local.get $cp) (i32.const 12))))
                              (i32.store8 (i32.add (local.get $o) (i32.const 1))
                                (i32.or (i32.const 0x80) (i32.and (i32.shr_u (local.get $cp) (i32.const 6)) (i32.const 0x3F))))
                              (i32.store8 (i32.add (local.get $o) (i32.const 2))
                                (i32.or (i32.const 0x80) (i32.and (local.get $cp) (i32.const 0x3F))))
                              (local.set $o (i32.add (local.get $o) (i32.const 3))))
                            (else
                              (i32.store8 (local.get $o) (i32.or (i32.const 0xF0) (i32.shr_u (local.get $cp) (i32.const 18))))
                              (i32.store8 (i32.add (local.get $o) (i32.const 1))
                                (i32.or (i32.const 0x80) (i32.and (i32.shr_u (local.get $cp) (i32.const 12)) (i32.const 0x3F))))
                              (i32.store8 (i32.add (local.get $o) (i32.const 2))
                                (i32.or (i32.const 0x80) (i32.and (i32.shr_u (local.get $cp) (i32.const 6)) (i32.const 0x3F))))
                              (i32.store8 (i32.add (local.get $o) (i32.const 3))
                                (i32.or (i32.const 0x80) (i32.and (local.get $cp) (i32.const 0x3F))))
                              (local.set $o (i32.add (local.get $o) (i32.const 4)))))))))
                  (br $esc)))
              (i32.store8 (local.get $o) (local.get $e))
              (local.set $o (i32.add (local.get $o) (i32.const 1))))))
      (br $l)))
  (local.get $o))

  ;; ---- line scanning ------------------------------------------------------
  ;; Scan a raw JSON string [p, end) for line boundaries (the "\n" escape).
  ;; If $starts != 0, records line starts: starts[0]=p, starts[n]=end.
  ;; Returns the number of lines n. A line is [starts[i], starts[i+1]) and
  ;; includes its trailing "\n" escape, except the last line when the text
  ;; does not end with a newline.
  (func $scanLines (param $p i32) (param $end i32) (param $starts i32) (result i32)
    (local $pos i32) (local $q i32) (local $n i32)
    (local.set $pos (local.get $p))
    (local.set $n (i32.const 0))
    (if (i32.ne (local.get $starts) (i32.const 0))
      (then (i32.store (local.get $starts) (local.get $p))))
    (block $done
      (loop $l
        (local.set $q (call $findByte (local.get $pos) (local.get $end) (i32.const 0x5C)))
        (br_if $done (i32.eq (local.get $q) (i32.const -1)))
        (if (i32.and (i32.lt_u (i32.add (local.get $q) (i32.const 1)) (local.get $end))
                     (i32.eq (i32.load8_u (i32.add (local.get $q) (i32.const 1))) (i32.const 0x6E)))
          (then
            (local.set $n (i32.add (local.get $n) (i32.const 1)))
            (if (i32.ne (local.get $starts) (i32.const 0))
              (then (i32.store (i32.add (local.get $starts) (i32.mul (local.get $n) (i32.const 4)))
                (i32.add (local.get $q) (i32.const 2)))))
            (local.set $pos (i32.add (local.get $q) (i32.const 2))))
          (else
            (local.set $pos (i32.add (local.get $q) (i32.const 2)))
            (if (i32.gt_u (local.get $pos) (local.get $end))
              (then (local.set $pos (local.get $end))))))
        (br $l)))
    (if (i32.lt_u (local.get $pos) (local.get $end))
      (then (local.set $n (i32.add (local.get $n) (i32.const 1)))))
    (if (i32.ne (local.get $starts) (i32.const 0))
      (then (i32.store (i32.add (local.get $starts) (i32.mul (local.get $n) (i32.const 4)))
        (local.get $end))))
    (local.get $n))

  ;; ---- per-case state -----------------------------------------------------
  (global $c_nA (mut i32) (i32.const 0))
  (global $c_nB (mut i32) (i32.const 0))
  (global $c_startsA (mut i32) (i32.const 0))
  (global $c_startsB (mut i32) (i32.const 0))
  (global $c_idsA (mut i32) (i32.const 0))
  (global $c_idsB (mut i32) (i32.const 0))
  (global $c_nextId (mut i32) (i32.const 0))
  (global $c_occA (mut i32) (i32.const 0))
  (global $c_occB (mut i32) (i32.const 0))
  (global $c_posB (mut i32) (i32.const 0))
  (global $c_table (mut i32) (i32.const 0))
  (global $c_tableSize (mut i32) (i32.const 0))
  (global $c_tableMask (mut i32) (i32.const 0))
  (global $c_prefix (mut i32) (i32.const 0))
  (global $c_suffix (mut i32) (i32.const 0))
  (global $c_nAm (mut i32) (i32.const 0))
  (global $c_nBm (mut i32) (i32.const 0))
  (global $c_candA (mut i32) (i32.const 0))
  (global $c_candB (mut i32) (i32.const 0))
  (global $c_nCand (mut i32) (i32.const 0))
  (global $c_anchors (mut i32) (i32.const 0))
  (global $c_nAnch (mut i32) (i32.const 0))
  ;; Byte fill: set n bytes at $p to byte $v.
  (func $memset (param $p i32) (param $v i32) (param $n i32)
    (local $i i32)
    (local.set $i (i32.const 0))
    (block $done
      (loop $l
        (br_if $done (i32.ge_u (local.get $i) (local.get $n)))
        (i32.store8 (i32.add (local.get $p) (local.get $i)) (local.get $v))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $l))))
  ;; Smallest power of two >= $n (n >= 1).
  (func $nextPow2 (param $n i32) (result i32)
    (local $p i32)
    (local.set $p (i32.const 1))
    (block $done
      (loop $l
        (br_if $done (i32.ge_u (local.get $p) (local.get $n)))
        (local.set $p (i32.shl (local.get $p) (i32.const 1)))
        (br $l)))
    (local.get $p))
  ;; Intern one line: look up (start,len) in the hash table, inserting with
  ;; a fresh id when absent. Returns the id, or -1 on error.
  (func $internLine (param $start i32) (param $len i32) (result i32)
    (local $h i32) (local $idx i32) (local $e i32) (local $guard i32)
    (local.set $h (call $hash64 (local.get $start) (local.get $len)))
    (local.set $idx (i32.and (local.get $h) (global.get $c_tableMask)))
    (local.set $guard (i32.const 0))
    (block $found
      (loop $probe
        (br_if $found (i32.ge_u (local.get $guard) (global.get $c_tableSize)))
        (local.set $e (i32.add (global.get $c_table) (i32.mul (local.get $idx) (i32.const 16))))
        ;; Empty slot (id == -1): insert here.
        (if (i32.eq (i32.load (i32.add (local.get $e) (i32.const 12))) (i32.const -1))
          (then
            (i32.store (local.get $e) (local.get $h))
            (i32.store (i32.add (local.get $e) (i32.const 4)) (local.get $start))
            (i32.store (i32.add (local.get $e) (i32.const 8)) (local.get $len))
            (i32.store (i32.add (local.get $e) (i32.const 12)) (global.get $c_nextId))
            (global.set $c_nextId (i32.add (global.get $c_nextId) (i32.const 1)))
            (return (i32.load (i32.add (local.get $e) (i32.const 12))))))
        ;; Occupied: same hash, length and bytes?
        (if (i32.and (i32.eq (i32.load (local.get $e)) (local.get $h))
                     (i32.eq (i32.load (i32.add (local.get $e) (i32.const 8))) (local.get $len)))
          (then
            (if (i32.eqz (call $memcmp (local.get $start)
                            (i32.load (i32.add (local.get $e) (i32.const 4))) (local.get $len)))
              (then (return (i32.load (i32.add (local.get $e) (i32.const 12))))))))
        (local.set $idx (i32.and (i32.add (local.get $idx) (i32.const 1)) (global.get $c_tableMask)))
        (local.set $guard (i32.add (local.get $guard) (i32.const 1)))
        (br $probe)))
    (global.set $err (i32.const 1))
    (i32.const -1))
  ;; Intern both texts, build occurrence counts. Returns 0 on success.
  (func $internAll (result i32)
    (local $i i32) (local $id i32) (local $start i32) (local $len i32)
    (local $ts i32)
    ;; Table size: next pow2 >= 2*(nA+nB), clamped to [1024, 1<<19].
    (local.set $ts (call $nextPow2 (i32.mul (i32.add (global.get $c_nA) (global.get $c_nB)) (i32.const 2))))
    (if (i32.lt_u (local.get $ts) (i32.const 1024)) (then (local.set $ts (i32.const 1024))))
    (if (i32.gt_u (local.get $ts) (i32.const 524288)) (then (local.set $ts (i32.const 524288))))
    (global.set $c_tableSize (local.get $ts))
    (global.set $c_tableMask (i32.sub (local.get $ts) (i32.const 1)))
    (global.set $c_table (call $salloc (i32.mul (local.get $ts) (i32.const 16))))
    (if (i32.eqz (global.get $c_table)) (then (return (i32.const -1))))
    (call $memset (global.get $c_table) (i32.const 0xFF) (i32.mul (local.get $ts) (i32.const 16)))
    (global.set $c_idsA (call $salloc (i32.mul (global.get $c_nA) (i32.const 4))))
    (global.set $c_idsB (call $salloc (i32.mul (global.get $c_nB) (i32.const 4))))
    (if (i32.or (i32.eqz (global.get $c_idsA)) (i32.eqz (global.get $c_idsB)))
      (then (return (i32.const -1))))
    (global.set $c_nextId (i32.const 0))
    (local.set $i (i32.const 0))
    (block $doneA
      (loop $lA
        (br_if $doneA (i32.ge_u (local.get $i) (global.get $c_nA)))
        (local.set $start (i32.load (i32.add (global.get $c_startsA) (i32.mul (local.get $i) (i32.const 4)))))
        (local.set $len (i32.sub
          (i32.load (i32.add (global.get $c_startsA) (i32.mul (i32.add (local.get $i) (i32.const 1)) (i32.const 4))))
          (local.get $start)))
        (local.set $id (call $internLine (local.get $start) (local.get $len)))
        (if (i32.eq (local.get $id) (i32.const -1)) (then (return (i32.const -1))))
        (i32.store (i32.add (global.get $c_idsA) (i32.mul (local.get $i) (i32.const 4))) (local.get $id))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $lA)))
    (local.set $i (i32.const 0))
    (block $doneB
      (loop $lB
        (br_if $doneB (i32.ge_u (local.get $i) (global.get $c_nB)))
        (local.set $start (i32.load (i32.add (global.get $c_startsB) (i32.mul (local.get $i) (i32.const 4)))))
        (local.set $len (i32.sub
          (i32.load (i32.add (global.get $c_startsB) (i32.mul (i32.add (local.get $i) (i32.const 1)) (i32.const 4))))
          (local.get $start)))
        (local.set $id (call $internLine (local.get $start) (local.get $len)))
        (if (i32.eq (local.get $id) (i32.const -1)) (then (return (i32.const -1))))
        (i32.store (i32.add (global.get $c_idsB) (i32.mul (local.get $i) (i32.const 4))) (local.get $id))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $lB)))
    ;; Occurrence counts.
    (global.set $c_occA (call $salloc (i32.mul (global.get $c_nextId) (i32.const 4))))
    (global.set $c_occB (call $salloc (i32.mul (global.get $c_nextId) (i32.const 4))))
    (if (i32.or (i32.eqz (global.get $c_occA)) (i32.eqz (global.get $c_occB)))
      (then (return (i32.const -1))))
    (call $memset (global.get $c_occA) (i32.const 0) (i32.mul (global.get $c_nextId) (i32.const 4)))
    (call $memset (global.get $c_occB) (i32.const 0) (i32.mul (global.get $c_nextId) (i32.const 4)))
    (local.set $i (i32.const 0))
    (block $doneOA
      (loop $lOA
        (br_if $doneOA (i32.ge_u (local.get $i) (global.get $c_nA)))
        (local.set $id (i32.load (i32.add (global.get $c_idsA) (i32.mul (local.get $i) (i32.const 4)))))
        (i32.store (i32.add (global.get $c_occA) (i32.mul (local.get $id) (i32.const 4)))
          (i32.add (i32.load (i32.add (global.get $c_occA) (i32.mul (local.get $id) (i32.const 4)))) (i32.const 1)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $lOA)))
    (local.set $i (i32.const 0))
    (block $doneOB
      (loop $lOB
        (br_if $doneOB (i32.ge_u (local.get $i) (global.get $c_nB)))
        (local.set $id (i32.load (i32.add (global.get $c_idsB) (i32.mul (local.get $i) (i32.const 4)))))
        (i32.store (i32.add (global.get $c_occB) (i32.mul (local.get $id) (i32.const 4)))
          (i32.add (i32.load (i32.add (global.get $c_occB) (i32.mul (local.get $id) (i32.const 4)))) (i32.const 1)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $lOB)))
    (i32.const 0))
  ;; Common prefix/suffix trim on ids. Sets prefix, suffix, nAm, nBm.
  (func $trim
    (local $p i32) (local $s i32)
    (local.set $p (i32.const 0))
    (block $doneP
      (loop $lP
        (br_if $doneP (i32.or (i32.ge_u (local.get $p) (global.get $c_nA))
                              (i32.ge_u (local.get $p) (global.get $c_nB))))
        (br_if $doneP (i32.ne
          (i32.load (i32.add (global.get $c_idsA) (i32.mul (local.get $p) (i32.const 4))))
          (i32.load (i32.add (global.get $c_idsB) (i32.mul (local.get $p) (i32.const 4))))))
        (local.set $p (i32.add (local.get $p) (i32.const 1)))
        (br $lP)))
    (local.set $s (i32.const 0))
    (block $doneS
      (loop $lS
        (br_if $doneS (i32.or (i32.ge_u (local.get $s) (i32.sub (global.get $c_nA) (local.get $p)))
                              (i32.ge_u (local.get $s) (i32.sub (global.get $c_nB) (local.get $p)))))
        (br_if $doneS (i32.ne
          (i32.load (i32.add (global.get $c_idsA)
            (i32.mul (i32.sub (i32.sub (global.get $c_nA) (i32.const 1)) (local.get $s)) (i32.const 4))))
          (i32.load (i32.add (global.get $c_idsB)
            (i32.mul (i32.sub (i32.sub (global.get $c_nB) (i32.const 1)) (local.get $s)) (i32.const 4))))))
        (local.set $s (i32.add (local.get $s) (i32.const 1)))
        (br $lS)))
    (global.set $c_prefix (local.get $p))
    (global.set $c_suffix (local.get $s))
    (global.set $c_nAm (i32.sub (i32.sub (global.get $c_nA) (local.get $p)) (local.get $s)))
    (global.set $c_nBm (i32.sub (i32.sub (global.get $c_nB) (local.get $p)) (local.get $s))))
  ;; Is id $id repeated in either text?
  (func $rep (param $id i32) (result i32)
    (i32.or
      (i32.gt_u (i32.load (i32.add (global.get $c_occA) (i32.mul (local.get $id) (i32.const 4)))) (i32.const 1))
      (i32.gt_u (i32.load (i32.add (global.get $c_occB) (i32.mul (local.get $id) (i32.const 4)))) (i32.const 1))))
  ;; Id of middle-A line $i / middle-B line $j.
  (func $midA (param $i i32) (result i32)
    (i32.load (i32.add (global.get $c_idsA)
      (i32.mul (i32.add (global.get $c_prefix) (local.get $i)) (i32.const 4)))))
  (func $midB (param $j i32) (result i32)
    (i32.load (i32.add (global.get $c_idsB)
      (i32.mul (i32.add (global.get $c_prefix) (local.get $j)) (i32.const 4)))))
  ;; Anchor safety: 1 if the candidate (ai, bj) is safe, 0 otherwise.
  ;; K=6 bridge (same repeated value on both sides, in A or in B) and the
  ;; cross check (same repeated value on opposite sides across A/B, dist 2).
  (func $isSafe (param $ai i32) (param $bj i32) (result i32)
    (local $x i32) (local $y i32) (local $id i32)
    (local $lo i32) (local $hi i32)
    ;; Bridge in A: repeated id on both sides of ai within K=6.
    (local.set $lo (local.get $ai))
    (if (i32.gt_u (local.get $lo) (i32.const 6)) (then (local.set $lo (i32.sub (local.get $ai) (i32.const 6)))) (else (local.set $lo (i32.const 0))))
    (local.set $hi (i32.add (local.get $ai) (i32.const 7)))
    (if (i32.gt_u (local.get $hi) (global.get $c_nAm)) (then (local.set $hi (global.get $c_nAm))))
    (local.set $x (local.get $lo))
    (block $doneA
      (loop $lA
        (br_if $doneA (i32.ge_u (local.get $x) (local.get $ai)))
        (local.set $id (call $midA (local.get $x)))
        (if (call $rep (local.get $id))
          (then
            (local.set $y (i32.add (local.get $ai) (i32.const 1)))
            (block $doneA2
              (loop $lA2
                (br_if $doneA2 (i32.ge_u (local.get $y) (local.get $hi)))
                (if (i32.eq (call $midA (local.get $y)) (local.get $id))
                  (then (return (i32.const 0))))
                (local.set $y (i32.add (local.get $y) (i32.const 1)))
                (br $lA2)))))
        (local.set $x (i32.add (local.get $x) (i32.const 1)))
        (br $lA)))
    ;; Bridge in B: repeated id on both sides of bj within K=6.
    (local.set $lo (local.get $bj))
    (if (i32.gt_u (local.get $lo) (i32.const 6)) (then (local.set $lo (i32.sub (local.get $bj) (i32.const 6)))) (else (local.set $lo (i32.const 0))))
    (local.set $hi (i32.add (local.get $bj) (i32.const 7)))
    (if (i32.gt_u (local.get $hi) (global.get $c_nBm)) (then (local.set $hi (global.get $c_nBm))))
    (local.set $x (local.get $lo))
    (block $doneB
      (loop $lB
        (br_if $doneB (i32.ge_u (local.get $x) (local.get $bj)))
        (local.set $id (call $midB (local.get $x)))
        (if (call $rep (local.get $id))
          (then
            (local.set $y (i32.add (local.get $bj) (i32.const 1)))
            (block $doneB2
              (loop $lB2
                (br_if $doneB2 (i32.ge_u (local.get $y) (local.get $hi)))
                (if (i32.eq (call $midB (local.get $y)) (local.get $id))
                  (then (return (i32.const 0))))
                (local.set $y (i32.add (local.get $y) (i32.const 1)))
                (br $lB2)))))
        (local.set $x (i32.add (local.get $x) (i32.const 1)))
        (br $lB)))
    ;; Cross: repeated id on opposite sides across A/B, within distance 2.
    (local.set $lo (local.get $ai))
    (if (i32.gt_u (local.get $lo) (i32.const 2)) (then (local.set $lo (i32.sub (local.get $ai) (i32.const 2)))) (else (local.set $lo (i32.const 0))))
    (local.set $hi (i32.add (local.get $ai) (i32.const 3)))
    (if (i32.gt_u (local.get $hi) (global.get $c_nAm)) (then (local.set $hi (global.get $c_nAm))))
    (local.set $x (local.get $lo))
    (block $doneC
      (loop $lC
        (br_if $doneC (i32.ge_u (local.get $x) (local.get $hi)))
        (if (i32.ne (local.get $x) (local.get $ai))
          (then
            (local.set $id (call $midA (local.get $x)))
            (if (call $rep (local.get $id))
              (then
                (local.set $lo (local.get $bj))
                (if (i32.gt_u (local.get $lo) (i32.const 2)) (then (local.set $lo (i32.sub (local.get $bj) (i32.const 2)))) (else (local.set $lo (i32.const 0))))
                (local.set $y (local.get $lo))
                (block $doneC2
                  (loop $lC2
                    (br_if $doneC2 (i32.ge_u (local.get $y) (i32.add (local.get $bj) (i32.const 3))))
                    (br_if $doneC2 (i32.ge_u (local.get $y) (global.get $c_nBm)))
                    (if (i32.and (i32.ne (local.get $y) (local.get $bj))
                                 (i32.eq (call $midB (local.get $y)) (local.get $id)))
                      (then
                        (if (i32.ne (i32.lt_u (local.get $x) (local.get $ai)) (i32.lt_u (local.get $y) (local.get $bj)))
                          (then (return (i32.const 0))))))
                    (local.set $y (i32.add (local.get $y) (i32.const 1)))
                    (br $lC2)))))))
        (local.set $x (i32.add (local.get $x) (i32.const 1)))
        (br $lC)))
    (i32.const 1))
  ;; Build anchor candidates, LIS (patience), minRun 2 filter. Returns 0.
  (func $buildAnchors (result i32)
    (local $i i32) (local $j i32) (local $id i32) (local $bj i32)
    (local $t i32) (local $v i32) (local $lo i32) (local $hi i32) (local $mid i32)
    (local $piles i32) (local $pileIdx i32) (local $prev i32) (local $nPiles i32)
    (local $runStart i32) (local $w i32) (local $endRun i32)
    ;; posB: for each B' index, its B' position (unique lines only matter).
    (global.set $c_posB (call $salloc (i32.mul (global.get $c_nextId) (i32.const 4))))
    (if (i32.eqz (global.get $c_posB)) (then (return (i32.const -1))))
    (call $memset (global.get $c_posB) (i32.const 0xFF) (i32.mul (global.get $c_nextId) (i32.const 4)))
    (local.set $j (i32.const 0))
    (block $donePB
      (loop $lPB
        (br_if $donePB (i32.ge_u (local.get $j) (global.get $c_nBm)))
        (local.set $id (call $midB (local.get $j)))
        (i32.store (i32.add (global.get $c_posB) (i32.mul (local.get $id) (i32.const 4))) (local.get $j))
        (local.set $j (i32.add (local.get $j) (i32.const 1)))
        (br $lPB)))
    (global.set $c_candA (call $salloc (i32.mul (global.get $c_nAm) (i32.const 4))))
    (global.set $c_candB (call $salloc (i32.mul (global.get $c_nAm) (i32.const 4))))
    (if (i32.or (i32.eqz (global.get $c_candA)) (i32.eqz (global.get $c_candB)))
      (then (return (i32.const -1))))
    (global.set $c_nCand (i32.const 0))
    (local.set $i (i32.const 0))
    (block $doneC
      (loop $lC
        (br_if $doneC (i32.ge_u (local.get $i) (global.get $c_nAm)))
        (local.set $id (call $midA (local.get $i)))
        (if (i32.and
              (i32.eq (i32.load (i32.add (global.get $c_occA) (i32.mul (local.get $id) (i32.const 4)))) (i32.const 1))
              (i32.eq (i32.load (i32.add (global.get $c_occB) (i32.mul (local.get $id) (i32.const 4)))) (i32.const 1)))
          (then
            (local.set $bj (i32.load (i32.add (global.get $c_posB) (i32.mul (local.get $id) (i32.const 4)))))
            (if (i32.and (i32.ge_s (local.get $bj) (i32.const 0)) (call $isSafe (local.get $i) (local.get $bj)))
              (then
                (i32.store (i32.add (global.get $c_candA) (i32.mul (global.get $c_nCand) (i32.const 4))) (local.get $i))
                (i32.store (i32.add (global.get $c_candB) (i32.mul (global.get $c_nCand) (i32.const 4))) (local.get $bj))
                (global.set $c_nCand (i32.add (global.get $c_nCand) (i32.const 1)))))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $lC)))
    ;; Patience LIS over candB.
    (local.set $piles (call $salloc (i32.mul (global.get $c_nCand) (i32.const 4))))
    (local.set $pileIdx (call $salloc (i32.mul (global.get $c_nCand) (i32.const 4))))
    (local.set $prev (call $salloc (i32.mul (global.get $c_nCand) (i32.const 4))))
    (global.set $c_anchors (call $salloc (i32.mul (global.get $c_nCand) (i32.const 4))))
    (if (i32.or (i32.or (i32.eqz (local.get $piles)) (i32.eqz (local.get $pileIdx)))
                (i32.or (i32.eqz (local.get $prev)) (i32.eqz (global.get $c_anchors))))
      (then (return (i32.const -1))))
    (local.set $nPiles (i32.const 0))
    (local.set $t (i32.const 0))
    (block $doneL
      (loop $lL
        (br_if $doneL (i32.ge_u (local.get $t) (global.get $c_nCand)))
        (local.set $v (i32.load (i32.add (global.get $c_candB) (i32.mul (local.get $t) (i32.const 4)))))
        ;; lower_bound(v) over piles[0..nPiles)
        (local.set $lo (i32.const 0))
        (local.set $hi (local.get $nPiles))
        (block $doneBS
          (loop $lBS
            (br_if $doneBS (i32.ge_u (local.get $lo) (local.get $hi)))
            (local.set $mid (i32.shr_u (i32.add (local.get $lo) (local.get $hi)) (i32.const 1)))
            (if (i32.lt_s (i32.load (i32.add (local.get $piles) (i32.mul (local.get $mid) (i32.const 4)))) (local.get $v))
              (then (local.set $lo (i32.add (local.get $mid) (i32.const 1))))
              (else (local.set $hi (local.get $mid))))
            (br $lBS)))
        (if (i32.gt_u (local.get $lo) (i32.const 0))
          (then (i32.store (i32.add (local.get $prev) (i32.mul (local.get $t) (i32.const 4)))
            (i32.load (i32.add (local.get $pileIdx) (i32.mul (i32.sub (local.get $lo) (i32.const 1)) (i32.const 4))))))
          (else (i32.store (i32.add (local.get $prev) (i32.mul (local.get $t) (i32.const 4))) (i32.const -1))))
        (if (i32.eq (local.get $lo) (local.get $nPiles))
          (then
            (i32.store (i32.add (local.get $piles) (i32.mul (local.get $nPiles) (i32.const 4))) (local.get $v))
            (i32.store (i32.add (local.get $pileIdx) (i32.mul (local.get $nPiles) (i32.const 4))) (local.get $t))
            (local.set $nPiles (i32.add (local.get $nPiles) (i32.const 1))))
          (else
            (i32.store (i32.add (local.get $piles) (i32.mul (local.get $lo) (i32.const 4))) (local.get $v))
            (i32.store (i32.add (local.get $pileIdx) (i32.mul (local.get $lo) (i32.const 4))) (local.get $t))))
        (local.set $t (i32.add (local.get $t) (i32.const 1)))
        (br $lL)))
    ;; Reconstruct: walk prev from the last pile top, then reverse.
    (global.set $c_nAnch (i32.const 0))
    (if (i32.gt_u (local.get $nPiles) (i32.const 0))
      (then
        (local.set $t (i32.load (i32.add (local.get $pileIdx)
          (i32.mul (i32.sub (local.get $nPiles) (i32.const 1)) (i32.const 4)))))
        (block $doneR
          (loop $lR
            (br_if $doneR (i32.eq (local.get $t) (i32.const -1)))
            (i32.store (i32.add (global.get $c_anchors) (i32.mul (global.get $c_nAnch) (i32.const 4))) (local.get $t))
            (global.set $c_nAnch (i32.add (global.get $c_nAnch) (i32.const 1)))
            (local.set $t (i32.load (i32.add (local.get $prev) (i32.mul (local.get $t) (i32.const 4)))))
            (br $lR)))
        ;; Reverse anchors[0..nAnch).
        (local.set $i (i32.const 0))
        (block $doneRev
          (loop $lRev
            (br_if $doneRev (i32.ge_u (local.get $i) (i32.div_u (global.get $c_nAnch) (i32.const 2))))
            (local.set $j (i32.sub (i32.sub (global.get $c_nAnch) (i32.const 1)) (local.get $i)))
            (local.set $v (i32.load (i32.add (global.get $c_anchors) (i32.mul (local.get $i) (i32.const 4)))))
            (i32.store (i32.add (global.get $c_anchors) (i32.mul (local.get $i) (i32.const 4)))
              (i32.load (i32.add (global.get $c_anchors) (i32.mul (local.get $j) (i32.const 4)))))
            (i32.store (i32.add (global.get $c_anchors) (i32.mul (local.get $j) (i32.const 4))) (local.get $v))
            (local.set $i (i32.add (local.get $i) (i32.const 1)))
            (br $lRev)))))
    ;; minRun 2: keep only anchors in runs of >= 2 consecutive
    ;; (candA+1, candB+1) steps. In-place compaction.
    (local.set $w (i32.const 0))
    (local.set $runStart (i32.const 0))
    (local.set $i (i32.const 1))
    (block $doneMR
      (loop $lMR
        (br_if $doneMR (i32.gt_u (local.get $i) (global.get $c_nAnch)))
        ;; WAT i32.or does NOT short-circuit, so the i==nAnch case must be
        ;; branched explicitly: anchors[nAnch] is out of bounds.
        (local.set $endRun (i32.const 0))
        (if (i32.eq (local.get $i) (global.get $c_nAnch))
          (then (local.set $endRun (i32.const 1)))
          (else
            (if (i32.or
                  (i32.ne
                    (i32.load (i32.add (global.get $c_candA) (i32.mul (i32.load (i32.add (global.get $c_anchors) (i32.mul (local.get $i) (i32.const 4)))) (i32.const 4))))
                    (i32.add (i32.load (i32.add (global.get $c_candA) (i32.mul (i32.load (i32.add (global.get $c_anchors) (i32.mul (i32.sub (local.get $i) (i32.const 1)) (i32.const 4)))) (i32.const 4)))) (i32.const 1)))
                  (i32.ne
                    (i32.load (i32.add (global.get $c_candB) (i32.mul (i32.load (i32.add (global.get $c_anchors) (i32.mul (local.get $i) (i32.const 4)))) (i32.const 4))))
                    (i32.add (i32.load (i32.add (global.get $c_candB) (i32.mul (i32.load (i32.add (global.get $c_anchors) (i32.mul (i32.sub (local.get $i) (i32.const 1)) (i32.const 4)))) (i32.const 4)))) (i32.const 1))))
              (then (local.set $endRun (i32.const 1))))))
        (if (local.get $endRun)
          (then
            ;; Run [runStart, i): keep it if length >= 2.
            (if (i32.ge_u (i32.sub (local.get $i) (local.get $runStart)) (i32.const 2))
              (then
                (local.set $j (local.get $runStart))
                (block $doneCopy
                  (loop $lCopy
                    (br_if $doneCopy (i32.ge_u (local.get $j) (local.get $i)))
                    (i32.store (i32.add (global.get $c_anchors) (i32.mul (local.get $w) (i32.const 4)))
                      (i32.load (i32.add (global.get $c_anchors) (i32.mul (local.get $j) (i32.const 4)))))
                    (local.set $w (i32.add (local.get $w) (i32.const 1)))
                    (local.set $j (i32.add (local.get $j) (i32.const 1)))
                    (br $lCopy)))))
            (local.set $runStart (local.get $i))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $lMR)))
    (global.set $c_nAnch (local.get $w))
    (i32.const 0))

  ;; ---- Myers primitives ---------------------------------------------------
  (global $c_vtArena (mut i32) (i32.const 0))
  (global $c_vtCap (mut i32) (i32.const 0))
  (global $c_tmpRuns (mut i32) (i32.const 0))
  (global $c_tmpRunsCap (mut i32) (i32.const 0))
  (global $c_dist0 (mut i32) (i32.const 0))
  (global $c_dist1 (mut i32) (i32.const 0))
  (global $c_runs (mut i32) (i32.const 0))
  (global $c_nRuns (mut i32) (i32.const 0))
  (global $c_runsCap (mut i32) (i32.const 0))
  ;; Append a run to the temp-runs buffer, merging with the last run when
  ;; the kind matches. Returns the new run count.
  (func $pushTmpRun (param $kind i32) (param $count i32) (param $n i32) (result i32)
    (local $last i32)
    (if (i32.le_s (local.get $count) (i32.const 0)) (then (return (local.get $n))))
    (if (i32.gt_u (local.get $n) (i32.const 0))
      (then
        (local.set $last (i32.add (global.get $c_tmpRuns) (i32.mul (i32.sub (local.get $n) (i32.const 1)) (i32.const 8))))
        (if (i32.eq (i32.load (local.get $last)) (local.get $kind))
          (then
            (i32.store (i32.add (local.get $last) (i32.const 4))
              (i32.add (i32.load (i32.add (local.get $last) (i32.const 4))) (local.get $count)))
            (return (local.get $n))))))
    (if (i32.ge_u (local.get $n) (global.get $c_tmpRunsCap))
      (then (global.set $err (i32.const 1)) (return (local.get $n))))
    (i32.store (i32.add (global.get $c_tmpRuns) (i32.mul (local.get $n) (i32.const 8))) (local.get $kind))
    (i32.store (i32.add (global.get $c_tmpRuns) (i32.add (i32.mul (local.get $n) (i32.const 8)) (i32.const 4))) (local.get $count))
    (i32.add (local.get $n) (i32.const 1)))
  ;; Exact Myers (V-trace) for middle-A[a0..a1) x middle-B[b0..b1).
  ;; Writes runs (kind,count) i32 pairs into $c_tmpRuns (reversed order is
  ;; fixed by reversing in place). Returns the run count, or -1 on error
  ;; (segment too big for the V-trace arena: the caller falls back to JS).
  ;; kind: 0=keep, 1=delete, 2=insert. Mirrors the oracle's editRunsExact,
  ;; including the deletion-preferred tie-break.
  (func $editRunsExact (param $a0 i32) (param $a1 i32) (param $b0 i32) (param $b1 i32) (result i32)
    (local $N i32) (local $M i32) (local $d i32) (local $k i32) (local $x i32) (local $y i32)
    (local $idx i32) (local $iDel i32) (local $iIns i32)
    (local $xDelPrev i32) (local $xInsPrev i32)
    (local $canRemove i32) (local $canAdd i32)
    (local $byDel i32) (local $byIns i32)
    (local $off i32) (local $offPrev i32) (local $v i32)
    (local $termD i32) (local $termK i32) (local $termX i32)
    (local $n i32) (local $i i32) (local $j i32) (local $tmp i32)
    (local $xEdit i32) (local $isDel i32) (local $snake i32)
    (local.set $N (i32.sub (local.get $a1) (local.get $a0)))
    (local.set $M (i32.sub (local.get $b1) (local.get $b0)))
    (if (i32.and (i32.eqz (local.get $N)) (i32.eqz (local.get $M))) (then (return (i32.const 0))))
    (if (i32.gt_u (i32.add (local.get $N) (local.get $M)) (i32.const 4000))
      (then (global.set $err (i32.const 1)) (return (i32.const -1))))
    (local.set $termD (i32.const -1))
    ;; d = 0: initial snake.
    (local.set $x (i32.const 0))
    (local.set $y (i32.const 0))
    (block $doneSnake0
      (loop $lSnake0
        (br_if $doneSnake0 (i32.or (i32.ge_u (local.get $x) (local.get $N)) (i32.ge_u (local.get $y) (local.get $M))))
        (br_if $doneSnake0 (i32.ne (call $midA (i32.add (local.get $a0) (local.get $x))) (call $midB (i32.add (local.get $b0) (local.get $y)))))
        (local.set $x (i32.add (local.get $x) (i32.const 1)))
        (local.set $y (i32.add (local.get $y) (i32.const 1)))
        (br $lSnake0)))
    (i32.store (global.get $c_vtArena) (i32.add (local.get $x) (i32.const 1)))
    (if (i32.and (i32.ge_u (local.get $x) (local.get $N)) (i32.ge_u (local.get $y) (local.get $M)))
      (then (local.set $termD (i32.const 0)) (local.set $termK (i32.const 0)) (local.set $termX (local.get $x))))
    ;; Forward pass, d = 1 .. N+M.
    (local.set $d (i32.const 1))
    (block $doneFwd
      (loop $lFwd
        (br_if $doneFwd (i32.ge_s (local.get $termD) (i32.const 0)))
        (br_if $doneFwd (i32.gt_u (local.get $d) (i32.add (local.get $N) (local.get $M))))
        ;; Arena capacity: V_d needs d+1 entries at off[d] = d*(d+1)/2.
        (local.set $off (i32.div_u (i32.mul (local.get $d) (i32.add (local.get $d) (i32.const 1))) (i32.const 2)))
        (if (i32.gt_u (i32.add (local.get $off) (i32.add (local.get $d) (i32.const 1))) (global.get $c_vtCap))
          (then (global.set $err (i32.const 1)) (return (i32.const -1))))
        (local.set $offPrev (i32.div_u (i32.mul (i32.sub (local.get $d) (i32.const 1)) (local.get $d)) (i32.const 2)))
        (local.set $k (i32.sub (i32.const 0) (local.get $d)))
        (block $doneK
          (loop $lK
            (br_if $doneK (i32.gt_s (local.get $k) (local.get $d)))
            (local.set $idx (i32.shr_s (i32.add (local.get $k) (local.get $d)) (i32.const 1)))
            (local.set $iDel (i32.sub (local.get $idx) (i32.const 1)))
            (local.set $iIns (local.get $idx))
            (local.set $xDelPrev (i32.const -1))
            (if (i32.and (i32.ge_s (local.get $iDel) (i32.const 0)) (i32.lt_u (local.get $iDel) (local.get $d)))
              (then (local.set $xDelPrev (i32.sub
                (i32.load (i32.add (global.get $c_vtArena) (i32.mul (i32.add (local.get $offPrev) (local.get $iDel)) (i32.const 4))))
                (i32.const 1)))))
            (local.set $xInsPrev (i32.const -1))
            (if (i32.and (i32.ge_s (local.get $iIns) (i32.const 0)) (i32.lt_u (local.get $iIns) (local.get $d)))
              (then (local.set $xInsPrev (i32.sub
                (i32.load (i32.add (global.get $c_vtArena) (i32.mul (i32.add (local.get $offPrev) (local.get $iIns)) (i32.const 4))))
                (i32.const 1)))))
            (local.set $canRemove (i32.and (i32.ge_s (local.get $xDelPrev) (i32.const 0)) (i32.lt_u (local.get $xDelPrev) (local.get $N))))
            (local.set $canAdd (i32.and (i32.ge_s (local.get $xInsPrev) (i32.const 0))
              (i32.le_u (i32.sub (local.get $xInsPrev) (local.get $k)) (local.get $M))))
            (if (i32.or (local.get $canRemove) (local.get $canAdd))
              (then
                (local.set $byDel (i32.const -2))
                (if (local.get $canRemove) (then (local.set $byDel (i32.add (local.get $xDelPrev) (i32.const 1)))))
                (local.set $byIns (i32.const -2))
                (if (local.get $canAdd) (then (local.set $byIns (local.get $xInsPrev))))
                (if (i32.ge_s (local.get $byDel) (local.get $byIns))
                  (then (local.set $x (local.get $byDel)))
                  (else (local.set $x (local.get $byIns))))
                (local.set $y (i32.sub (local.get $x) (local.get $k)))
                (block $doneSnake
                  (loop $lSnake
                    (br_if $doneSnake (i32.or (i32.ge_u (local.get $x) (local.get $N)) (i32.ge_u (local.get $y) (local.get $M))))
                    (br_if $doneSnake (i32.ne (call $midA (i32.add (local.get $a0) (local.get $x))) (call $midB (i32.add (local.get $b0) (local.get $y)))))
                    (local.set $x (i32.add (local.get $x) (i32.const 1)))
                    (local.set $y (i32.add (local.get $y) (i32.const 1)))
                    (br $lSnake)))
                (i32.store (i32.add (global.get $c_vtArena) (i32.mul (i32.add (local.get $off) (local.get $idx)) (i32.const 4)))
                  (i32.add (local.get $x) (i32.const 1)))
                (if (i32.and (i32.ge_u (local.get $x) (local.get $N)) (i32.ge_u (local.get $y) (local.get $M)))
                  (then
                    (local.set $termD (local.get $d))
                    (local.set $termK (local.get $k))
                    (local.set $termX (local.get $x))
                    (br $doneK))))
              (else
                (i32.store (i32.add (global.get $c_vtArena) (i32.mul (i32.add (local.get $off) (local.get $idx)) (i32.const 4)))
                  (i32.const 0))))
            (local.set $k (i32.add (local.get $k) (i32.const 2)))
            (br $lK)))
        (local.set $d (i32.add (local.get $d) (i32.const 1)))
        (br $lFwd)))
    (if (i32.lt_s (local.get $termD) (i32.const 0))
      (then (global.set $err (i32.const 1)) (return (i32.const -1))))
    ;; Backtrack from (termD, termK, termX).
    (local.set $d (local.get $termD))
    (local.set $k (local.get $termK))
    (local.set $x (local.get $termX))
    (local.set $y (i32.sub (local.get $x) (local.get $k)))
    (local.set $n (i32.const 0))
    (block $doneBT
      (loop $lBT
        (br_if $doneBT (i32.le_s (local.get $d) (i32.const 0)))
        (local.set $offPrev (i32.div_u (i32.mul (i32.sub (local.get $d) (i32.const 1)) (local.get $d)) (i32.const 2)))
        (local.set $idx (i32.shr_s (i32.add (local.get $k) (local.get $d)) (i32.const 1)))
        (local.set $iDel (i32.sub (local.get $idx) (i32.const 1)))
        (local.set $iIns (local.get $idx))
        (local.set $xDelPrev (i32.const -1))
        (if (i32.and (i32.ge_s (local.get $iDel) (i32.const 0)) (i32.lt_u (local.get $iDel) (local.get $d)))
          (then (local.set $xDelPrev (i32.sub
            (i32.load (i32.add (global.get $c_vtArena) (i32.mul (i32.add (local.get $offPrev) (local.get $iDel)) (i32.const 4))))
            (i32.const 1)))))
        (local.set $xInsPrev (i32.const -1))
        (if (i32.and (i32.ge_s (local.get $iIns) (i32.const 0)) (i32.lt_u (local.get $iIns) (local.get $d)))
          (then (local.set $xInsPrev (i32.sub
            (i32.load (i32.add (global.get $c_vtArena) (i32.mul (i32.add (local.get $offPrev) (local.get $iIns)) (i32.const 4))))
            (i32.const 1)))))
        (local.set $canRemove (i32.and (i32.ge_s (local.get $xDelPrev) (i32.const 0)) (i32.lt_u (local.get $xDelPrev) (local.get $N))))
        (local.set $canAdd (i32.and (i32.ge_s (local.get $xInsPrev) (i32.const 0))
          (i32.le_u (i32.sub (local.get $xInsPrev) (local.get $k)) (local.get $M))))
        (local.set $byDel (i32.const -2))
        (if (local.get $canRemove) (then (local.set $byDel (i32.add (local.get $xDelPrev) (i32.const 1)))))
        (local.set $byIns (i32.const -2))
        (if (local.get $canAdd) (then (local.set $byIns (local.get $xInsPrev))))
        (if (i32.ge_s (local.get $byDel) (local.get $byIns))
          (then (local.set $xEdit (local.get $byDel)) (local.set $isDel (i32.const 1)))
          (else (local.set $xEdit (local.get $byIns)) (local.set $isDel (i32.const 0))))
        (local.set $snake (i32.sub (local.get $x) (local.get $xEdit)))
        (local.set $n (call $pushTmpRun (i32.const 0) (local.get $snake) (local.get $n)))
        (if (local.get $isDel)
          (then
            (local.set $n (call $pushTmpRun (i32.const 1) (i32.const 1) (local.get $n)))
            (local.set $k (i32.sub (local.get $k) (i32.const 1)))
            (local.set $x (local.get $xDelPrev)))
          (else
            (local.set $n (call $pushTmpRun (i32.const 2) (i32.const 1) (local.get $n)))
            (local.set $k (i32.add (local.get $k) (i32.const 1)))
            (local.set $x (local.get $xInsPrev))))
        (local.set $y (i32.sub (local.get $x) (local.get $k)))
        (local.set $d (i32.sub (local.get $d) (i32.const 1)))
        (br $lBT)))
    ;; d == 0: initial snake.
    (local.set $n (call $pushTmpRun (i32.const 0) (local.get $x) (local.get $n)))
    ;; Reverse the runs in place.
    (local.set $i (i32.const 0))
    (block $doneRev
      (loop $lRev
        (br_if $doneRev (i32.ge_u (local.get $i) (i32.div_u (local.get $n) (i32.const 2))))
        (local.set $j (i32.sub (i32.sub (local.get $n) (i32.const 1)) (local.get $i)))
        (local.set $tmp (i32.load (i32.add (global.get $c_tmpRuns) (i32.mul (local.get $i) (i32.const 8)))))
        (i32.store (i32.add (global.get $c_tmpRuns) (i32.mul (local.get $i) (i32.const 8)))
          (i32.load (i32.add (global.get $c_tmpRuns) (i32.mul (local.get $j) (i32.const 8)))))
        (i32.store (i32.add (global.get $c_tmpRuns) (i32.mul (local.get $j) (i32.const 8))) (local.get $tmp))
        (local.set $tmp (i32.load (i32.add (global.get $c_tmpRuns) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4)))))
        (i32.store (i32.add (global.get $c_tmpRuns) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4)))
          (i32.load (i32.add (global.get $c_tmpRuns) (i32.add (i32.mul (local.get $j) (i32.const 8)) (i32.const 4)))))
        (i32.store (i32.add (global.get $c_tmpRuns) (i32.add (i32.mul (local.get $j) (i32.const 8)) (i32.const 4))) (local.get $tmp))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $lRev)))
    (local.get $n))
  ;; Forward-only Myers distance for middle-A[a0..a1) x middle-B[b0..b1).
  ;; Two V rows ping-pong; same tie-break as the oracle's dist.
  (func $dist (param $a0 i32) (param $a1 i32) (param $b0 i32) (param $b1 i32) (result i32)
    (local $N i32) (local $M i32) (local $d i32) (local $k i32) (local $x i32) (local $y i32)
    (local $idx i32) (local $iDel i32) (local $iIns i32)
    (local $xDelPrev i32) (local $xInsPrev i32)
    (local $canRemove i32) (local $canAdd i32)
    (local $byDel i32) (local $byIns i32)
    (local $rowPrev i32) (local $rowCur i32) (local $tmp i32)
    (local.set $N (i32.sub (local.get $a1) (local.get $a0)))
    (local.set $M (i32.sub (local.get $b1) (local.get $b0)))
    (if (i32.eqz (local.get $N)) (then (return (local.get $M))))
    (if (i32.eqz (local.get $M)) (then (return (local.get $N))))
    (local.set $rowPrev (global.get $c_dist0))
    (local.set $rowCur (global.get $c_dist1))
    ;; d = 0.
    (local.set $x (i32.const 0))
    (local.set $y (i32.const 0))
    (block $doneSnake0
      (loop $lSnake0
        (br_if $doneSnake0 (i32.or (i32.ge_u (local.get $x) (local.get $N)) (i32.ge_u (local.get $y) (local.get $M))))
        (br_if $doneSnake0 (i32.ne (call $midA (i32.add (local.get $a0) (local.get $x))) (call $midB (i32.add (local.get $b0) (local.get $y)))))
        (local.set $x (i32.add (local.get $x) (i32.const 1)))
        (local.set $y (i32.add (local.get $y) (i32.const 1)))
        (br $lSnake0)))
    (i32.store (local.get $rowPrev) (i32.add (local.get $x) (i32.const 1)))
    (if (i32.and (i32.ge_u (local.get $x) (local.get $N)) (i32.ge_u (local.get $y) (local.get $M)))
      (then (return (i32.const 0))))
    (local.set $d (i32.const 1))
    (block $doneD
      (loop $lD
        (br_if $doneD (i32.gt_u (local.get $d) (i32.add (local.get $N) (local.get $M))))
        (local.set $k (i32.sub (i32.const 0) (local.get $d)))
        (block $doneK
          (loop $lK
            (br_if $doneK (i32.gt_s (local.get $k) (local.get $d)))
            (local.set $idx (i32.shr_s (i32.add (local.get $k) (local.get $d)) (i32.const 1)))
            (local.set $iDel (i32.sub (local.get $idx) (i32.const 1)))
            (local.set $iIns (local.get $idx))
            (local.set $xDelPrev (i32.const -1))
            (if (i32.and (i32.ge_s (local.get $iDel) (i32.const 0)) (i32.lt_u (local.get $iDel) (local.get $d)))
              (then (local.set $xDelPrev (i32.sub (i32.load (i32.add (local.get $rowPrev) (i32.mul (local.get $iDel) (i32.const 4)))) (i32.const 1)))))
            (local.set $xInsPrev (i32.const -1))
            (if (i32.and (i32.ge_s (local.get $iIns) (i32.const 0)) (i32.lt_u (local.get $iIns) (local.get $d)))
              (then (local.set $xInsPrev (i32.sub (i32.load (i32.add (local.get $rowPrev) (i32.mul (local.get $iIns) (i32.const 4)))) (i32.const 1)))))
            (local.set $canRemove (i32.and (i32.ge_s (local.get $xDelPrev) (i32.const 0)) (i32.lt_u (local.get $xDelPrev) (local.get $N))))
            (local.set $canAdd (i32.and (i32.ge_s (local.get $xInsPrev) (i32.const 0))
              (i32.le_u (i32.sub (local.get $xInsPrev) (local.get $k)) (local.get $M))))
            (if (i32.or (local.get $canRemove) (local.get $canAdd))
              (then
                (local.set $byDel (i32.const -2))
                (if (local.get $canRemove) (then (local.set $byDel (i32.add (local.get $xDelPrev) (i32.const 1)))))
                (local.set $byIns (i32.const -2))
                (if (local.get $canAdd) (then (local.set $byIns (local.get $xInsPrev))))
                (if (i32.ge_s (local.get $byDel) (local.get $byIns))
                  (then (local.set $x (local.get $byDel)))
                  (else (local.set $x (local.get $byIns))))
                (local.set $y (i32.sub (local.get $x) (local.get $k)))
                (block $doneSnake
                  (loop $lSnake
                    (br_if $doneSnake (i32.or (i32.ge_u (local.get $x) (local.get $N)) (i32.ge_u (local.get $y) (local.get $M))))
                    (br_if $doneSnake (i32.ne (call $midA (i32.add (local.get $a0) (local.get $x))) (call $midB (i32.add (local.get $b0) (local.get $y)))))
                    (local.set $x (i32.add (local.get $x) (i32.const 1)))
                    (local.set $y (i32.add (local.get $y) (i32.const 1)))
                    (br $lSnake)))
                (i32.store (i32.add (local.get $rowCur) (i32.mul (local.get $idx) (i32.const 4))) (i32.add (local.get $x) (i32.const 1)))
                (if (i32.and (i32.ge_u (local.get $x) (local.get $N)) (i32.ge_u (local.get $y) (local.get $M)))
                  (then (return (local.get $d)))))
              (else
                (i32.store (i32.add (local.get $rowCur) (i32.mul (local.get $idx) (i32.const 4))) (i32.const 0))))
            (local.set $k (i32.add (local.get $k) (i32.const 2)))
            (br $lK)))
        ;; Swap rows.
        (local.set $tmp (local.get $rowPrev))
        (local.set $rowPrev (local.get $rowCur))
        (local.set $rowCur (local.get $tmp))
        (local.set $d (i32.add (local.get $d) (i32.const 1)))
        (br $lD)))
    (i32.add (local.get $N) (local.get $M)))
  ;; Distance of the segment AFTER anchor $i (between anchor i and i+1);
  ;; i=-1 is the head, i=nAnch is the tail.
  (func $segD (param $i i32) (result i32)
    (local $pa i32) (local $pb i32) (local $na i32) (local $nb i32)
    (if (i32.lt_s (local.get $i) (i32.const 0))
      (then (local.set $pa (i32.const -1)) (local.set $pb (i32.const -1)))
      (else
        (local.set $pa (i32.load (i32.add (global.get $c_candA)
          (i32.mul (i32.load (i32.add (global.get $c_anchors) (i32.mul (local.get $i) (i32.const 4)))) (i32.const 4)))))
        (local.set $pb (i32.load (i32.add (global.get $c_candB)
          (i32.mul (i32.load (i32.add (global.get $c_anchors) (i32.mul (local.get $i) (i32.const 4)))) (i32.const 4)))))))
    (if (i32.ge_u (i32.add (local.get $i) (i32.const 1)) (global.get $c_nAnch))
      (then (local.set $na (global.get $c_nAm)) (local.set $nb (global.get $c_nBm)))
      (else
        (local.set $na (i32.load (i32.add (global.get $c_candA)
          (i32.mul (i32.load (i32.add (global.get $c_anchors) (i32.mul (i32.add (local.get $i) (i32.const 1)) (i32.const 4)))) (i32.const 4)))))
        (local.set $nb (i32.load (i32.add (global.get $c_candB)
          (i32.mul (i32.load (i32.add (global.get $c_anchors) (i32.mul (i32.add (local.get $i) (i32.const 1)) (i32.const 4)))) (i32.const 4)))))))
    (call $dist (i32.add (local.get $pa) (i32.const 1)) (local.get $na)
      (i32.add (local.get $pb) (i32.const 1)) (local.get $nb)))

  ;; ---- repair -------------------------------------------------------------
  (global $c_runList (mut i32) (i32.const 0))
  (global $c_queue (mut i32) (i32.const 0))
  (global $c_inWork (mut i32) (i32.const 0))
  ;; Does the exact Myers script for the merged segment sacrifice the
  ;; anchor line (ca, cb)? Returns 1 when sacrificed, 0 when kept, and 0
  ;; when the segment is too big to decide (conservative: no tie-drop).
  (func $mergedSacrifices (param $pa i32) (param $na i32) (param $pb i32) (param $nb i32)
        (param $ca i32) (param $cb i32) (result i32)
    (local $n i32) (local $i i32) (local $xa i32) (local $xb i32)
    (local $kind i32) (local $count i32)
    (local.set $n (call $editRunsExact (i32.add (local.get $pa) (i32.const 1)) (local.get $na)
      (i32.add (local.get $pb) (i32.const 1)) (local.get $nb)))
    (if (i32.lt_s (local.get $n) (i32.const 0)) (then (return (i32.const 0))))
    (local.set $xa (i32.add (local.get $pa) (i32.const 1)))
    (local.set $xb (i32.add (local.get $pb) (i32.const 1)))
    (local.set $i (i32.const 0))
    (block $done
      (loop $l
        (br_if $done (i32.ge_u (local.get $i) (local.get $n)))
        (local.set $kind (i32.load (i32.add (global.get $c_tmpRuns) (i32.mul (local.get $i) (i32.const 8)))))
        (local.set $count (i32.load (i32.add (global.get $c_tmpRuns) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4)))))
        (if (i32.eqz (local.get $kind))
          (then
            (if (i32.and (i32.and
                  (i32.and (i32.ge_u (local.get $ca) (local.get $xa)) (i32.lt_u (local.get $ca) (i32.add (local.get $xa) (local.get $count))))
                  (i32.and (i32.ge_u (local.get $cb) (local.get $xb)) (i32.lt_u (local.get $cb) (i32.add (local.get $xb) (local.get $count)))))
                  (i32.eq (i32.sub (local.get $cb) (local.get $xb)) (i32.sub (local.get $ca) (local.get $xa))))
              (then (return (i32.const 0))))
            (local.set $xa (i32.add (local.get $xa) (local.get $count)))
            (local.set $xb (i32.add (local.get $xb) (local.get $count))))
          (else
            (if (i32.eq (local.get $kind) (i32.const 1))
              (then (local.set $xa (i32.add (local.get $xa) (local.get $count))))
              (else (local.set $xb (i32.add (local.get $xb) (local.get $count)))))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $l)))
    (i32.const 1))
  ;; Does the exact Myers script for the merged segment sacrifice EVERY
  ;; anchor line of the run A[cs..ce] <-> B[ds..de]? Returns 1 when all are
  ;; sacrificed, 0 when any is kept (or the segment is too big to decide).
  (func $mergedSacrificesRun (param $pa i32) (param $na i32) (param $pb i32) (param $nb i32)
        (param $cs i32) (param $ce i32) (param $ds i32) (param $de i32) (result i32)
    (local $n i32) (local $i i32) (local $xa i32) (local $xb i32)
    (local $kind i32) (local $count i32) (local $lo i32) (local $hi i32)
    (local.set $n (call $editRunsExact (i32.add (local.get $pa) (i32.const 1)) (local.get $na)
      (i32.add (local.get $pb) (i32.const 1)) (local.get $nb)))
    (if (i32.lt_s (local.get $n) (i32.const 0)) (then (return (i32.const 0))))
    (local.set $xa (i32.add (local.get $pa) (i32.const 1)))
    (local.set $xb (i32.add (local.get $pb) (i32.const 1)))
    (local.set $i (i32.const 0))
    (block $done
      (loop $l
        (br_if $done (i32.ge_u (local.get $i) (local.get $n)))
        (local.set $kind (i32.load (i32.add (global.get $c_tmpRuns) (i32.mul (local.get $i) (i32.const 8)))))
        (local.set $count (i32.load (i32.add (global.get $c_tmpRuns) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4)))))
        (if (i32.eqz (local.get $kind))
          (then
            (local.set $lo (local.get $xa))
            (if (i32.lt_s (local.get $lo) (local.get $cs)) (then (local.set $lo (local.get $cs))))
            (local.set $hi (i32.sub (i32.add (local.get $xa) (local.get $count)) (i32.const 1)))
            (if (i32.gt_s (local.get $hi) (local.get $ce)) (then (local.set $hi (local.get $ce))))
            (if (i32.and (i32.le_s (local.get $lo) (local.get $hi))
                         (i32.eq (i32.add (local.get $xb) (i32.sub (local.get $lo) (local.get $xa)))
                                 (i32.add (local.get $ds) (i32.sub (local.get $lo) (local.get $cs)))))
              (then (return (i32.const 0))))
            (local.set $xa (i32.add (local.get $xa) (local.get $count)))
            (local.set $xb (i32.add (local.get $xb) (local.get $count))))
          (else
            (if (i32.eq (local.get $kind) (i32.const 1))
              (then (local.set $xa (i32.add (local.get $xa) (local.get $count))))
              (else (local.set $xb (i32.add (local.get $xb) (local.get $count)))))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $l)))
    (i32.const 1))
  ;; Remove anchors[s..e] (inclusive) from the anchor list.
  (func $spliceAnchors (param $s i32) (param $e i32)
    (local $n i32) (local $i i32)
    (local.set $n (i32.sub (i32.add (local.get $e) (i32.const 1)) (local.get $s)))
    (local.set $i (i32.add (local.get $e) (i32.const 1)))
    (block $done
      (loop $l
        (br_if $done (i32.ge_u (local.get $i) (global.get $c_nAnch)))
        (i32.store (i32.add (global.get $c_anchors) (i32.mul (i32.sub (local.get $i) (local.get $n)) (i32.const 4)))
          (i32.load (i32.add (global.get $c_anchors) (i32.mul (local.get $i) (i32.const 4)))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $l)))
    (global.set $c_nAnch (i32.sub (global.get $c_nAnch) (local.get $n))))
  ;; Runs of consecutive anchors (candA+1, candB+1 steps) into $c_runList
  ;; as (s, e) i32 pairs. Returns the run count.
  (func $runsOf (result i32)
    (local $n i32) (local $i i32) (local $j i32)
    (local.set $n (i32.const 0))
    (local.set $i (i32.const 0))
    (block $done
      (loop $l
        (br_if $done (i32.ge_u (local.get $i) (global.get $c_nAnch)))
        (local.set $j (local.get $i))
        (block $doneInner
          (loop $lInner
            (br_if $doneInner (i32.ge_u (i32.add (local.get $j) (i32.const 1)) (global.get $c_nAnch)))
            (br_if $doneInner (i32.ne
              (i32.load (i32.add (global.get $c_candA) (i32.mul (i32.load (i32.add (global.get $c_anchors) (i32.mul (i32.add (local.get $j) (i32.const 1)) (i32.const 4)))) (i32.const 4))))
              (i32.add (i32.load (i32.add (global.get $c_candA) (i32.mul (i32.load (i32.add (global.get $c_anchors) (i32.mul (local.get $j) (i32.const 4)))) (i32.const 4)))) (i32.const 1))))
            (br_if $doneInner (i32.ne
              (i32.load (i32.add (global.get $c_candB) (i32.mul (i32.load (i32.add (global.get $c_anchors) (i32.mul (i32.add (local.get $j) (i32.const 1)) (i32.const 4)))) (i32.const 4))))
              (i32.add (i32.load (i32.add (global.get $c_candB) (i32.mul (i32.load (i32.add (global.get $c_anchors) (i32.mul (local.get $j) (i32.const 4)))) (i32.const 4)))) (i32.const 1))))
            (local.set $j (i32.add (local.get $j) (i32.const 1)))
            (br $lInner)))
        (i32.store (i32.add (global.get $c_runList) (i32.mul (local.get $n) (i32.const 8))) (local.get $i))
        (i32.store (i32.add (global.get $c_runList) (i32.add (i32.mul (local.get $n) (i32.const 8)) (i32.const 4))) (local.get $j))
        (local.set $n (i32.add (local.get $n) (i32.const 1)))
        (local.set $i (i32.add (local.get $j) (i32.const 1)))
        (br $l)))
    (local.get $n))
  ;; Anchor at index $i: its (candA, candB). Helper for readability.
  (func $anchA (param $i i32) (result i32)
    (i32.load (i32.add (global.get $c_candA)
      (i32.mul (i32.load (i32.add (global.get $c_anchors) (i32.mul (local.get $i) (i32.const 4)))) (i32.const 4)))))
  (func $anchB (param $i i32) (result i32)
    (i32.load (i32.add (global.get $c_candB)
      (i32.mul (i32.load (i32.add (global.get $c_anchors) (i32.mul (local.get $i) (i32.const 4)))) (i32.const 4)))))
  ;; The three-phase iterative repair. Returns the number of dropped anchors.
  (func $repair (result i32)
    (local $drops i32) (local $rounds i32) (local $anyDrop i32)
    (local $i i32) (local $pa i32) (local $pb i32) (local $na i32) (local $nb i32)
    (local $ca i32) (local $cb i32) (local $dSplit i32) (local $dMerged i32)
    (local $qHead i32) (local $qTail i32) (local $q i32)
    (local $s i32) (local $e i32) (local $cs i32) (local $ce i32) (local $ds i32) (local $de i32)
    (local $nRuns i32) (local $r i32) (local $droppedInPass i32) (local $passGuard i32)
    (local $dCluster i32) (local $dResolved i32) (local $k i32)
    (local $nSafe i32) (local $p i32) (local $q2 i32) (local $li i32)
    (local.set $drops (i32.const 0))
    (local.set $rounds (i32.const 0))
    (local.set $anyDrop (i32.const 1))
    (block $doneOuter
      (loop $lOuter
        (br_if $doneOuter (i32.eqz (local.get $anyDrop)))
        (br_if $doneOuter (i32.ge_u (local.get $rounds) (i32.const 10)))
        (local.set $rounds (i32.add (local.get $rounds) (i32.const 1)))
        (local.set $anyDrop (i32.const 0))
        ;; ---- Phase 1: single-anchor worklist (FIFO, insertion order). ----
        (local.set $qHead (i32.const 0))
        (local.set $qTail (i32.const 0))
        (call $memset (global.get $c_inWork) (i32.const 0) (global.get $c_nCand))
        (local.set $i (i32.const 0))
        (block $doneInit
          (loop $lInit
            (br_if $doneInit (i32.ge_u (local.get $i) (global.get $c_nAnch)))
            (if (i32.or (i32.gt_s (call $segD (i32.sub (local.get $i) (i32.const 1))) (i32.const 0))
                         (i32.gt_s (call $segD (local.get $i)) (i32.const 0)))
              (then
                (i32.store8 (i32.add (global.get $c_inWork) (local.get $i)) (i32.const 1))
                (i32.store (i32.add (global.get $c_queue) (i32.mul (local.get $qTail) (i32.const 4))) (local.get $i))
                (local.set $qTail (i32.add (local.get $qTail) (i32.const 1)))))
            (local.set $i (i32.add (local.get $i) (i32.const 1)))
            (br $lInit)))
        (block $doneP1
          (loop $lP1
            (br_if $doneP1 (i32.ge_u (local.get $qHead) (local.get $qTail)))
            (local.set $i (i32.load (i32.add (global.get $c_queue) (i32.mul (local.get $qHead) (i32.const 4)))))
            (local.set $qHead (i32.add (local.get $qHead) (i32.const 1)))
            (if (i32.and (i32.ge_s (local.get $i) (i32.const 0)) (i32.lt_u (local.get $i) (global.get $c_nCand)))
              (then (i32.store8 (i32.add (global.get $c_inWork) (local.get $i)) (i32.const 0))))
            (if (i32.or (i32.lt_s (local.get $i) (i32.const 0)) (i32.ge_u (local.get $i) (global.get $c_nAnch)))
              (then (br $lP1)))
            (if (i32.eq (local.get $i) (i32.const 0))
              (then (local.set $pa (i32.const -1)) (local.set $pb (i32.const -1)))
              (else (local.set $pa (call $anchA (i32.sub (local.get $i) (i32.const 1)))) (local.set $pb (call $anchB (i32.sub (local.get $i) (i32.const 1))))))
            (if (i32.eq (local.get $i) (i32.sub (global.get $c_nAnch) (i32.const 1)))
              (then (local.set $na (global.get $c_nAm)) (local.set $nb (global.get $c_nBm)))
              (else (local.set $na (call $anchA (i32.add (local.get $i) (i32.const 1)))) (local.set $nb (call $anchB (i32.add (local.get $i) (i32.const 1))))))
            (local.set $ca (call $anchA (local.get $i)))
            (local.set $cb (call $anchB (local.get $i)))
            (local.set $dSplit (i32.add
              (call $dist (i32.add (local.get $pa) (i32.const 1)) (local.get $ca) (i32.add (local.get $pb) (i32.const 1)) (local.get $cb))
              (call $dist (i32.add (local.get $ca) (i32.const 1)) (local.get $na) (i32.add (local.get $cb) (i32.const 1)) (local.get $nb))))
            (if (i32.eqz (local.get $dSplit)) (then (br $lP1)))
            (local.set $dMerged (call $dist (i32.add (local.get $pa) (i32.const 1)) (local.get $na) (i32.add (local.get $pb) (i32.const 1)) (local.get $nb)))
            (if (i32.or (i32.lt_s (local.get $dMerged) (local.get $dSplit))
                        (i32.and (i32.eq (local.get $dMerged) (local.get $dSplit))
                                 (call $mergedSacrifices (local.get $pa) (local.get $na) (local.get $pb) (local.get $nb) (local.get $ca) (local.get $cb))))
              (then
                (call $spliceAnchors (local.get $i) (local.get $i))
                (local.set $drops (i32.add (local.get $drops) (i32.const 1)))
                (local.set $anyDrop (i32.const 1))
                ;; Re-queue neighbours i-1 and i (new indices after splice).
                (local.set $q (i32.sub (local.get $i) (i32.const 1)))
                (if (i32.and (i32.ge_s (local.get $q) (i32.const 0)) (i32.lt_u (local.get $q) (global.get $c_nAnch)))
                  (then
                    (if (i32.eqz (i32.load8_u (i32.add (global.get $c_inWork) (local.get $q))))
                      (then
                        (i32.store8 (i32.add (global.get $c_inWork) (local.get $q)) (i32.const 1))
                        (i32.store (i32.add (global.get $c_queue) (i32.mul (local.get $qTail) (i32.const 4))) (local.get $q))
                        (local.set $qTail (i32.add (local.get $qTail) (i32.const 1)))))))
                (local.set $q (local.get $i))
                (if (i32.and (i32.ge_s (local.get $q) (i32.const 0)) (i32.lt_u (local.get $q) (global.get $c_nAnch)))
                  (then
                    (if (i32.eqz (i32.load8_u (i32.add (global.get $c_inWork) (local.get $q))))
                      (then
                        (i32.store8 (i32.add (global.get $c_inWork) (local.get $q)) (i32.const 1))
                        (i32.store (i32.add (global.get $c_queue) (i32.mul (local.get $qTail) (i32.const 4))) (local.get $q))
                        (local.set $qTail (i32.add (local.get $qTail) (i32.const 1)))))))))
            (br $lP1)))
        ;; ---- Phase 2: whole-run drops. ----
        (local.set $droppedInPass (i32.const 1))
        (local.set $passGuard (i32.const 0))
        (block $doneP2
          (loop $lP2
            (br_if $doneP2 (i32.eqz (local.get $droppedInPass)))
            (br_if $doneP2 (i32.ge_u (local.get $passGuard) (i32.const 200)))
            (local.set $passGuard (i32.add (local.get $passGuard) (i32.const 1)))
            (local.set $droppedInPass (i32.const 0))
            (local.set $nRuns (call $runsOf))
            (local.set $r (i32.const 0))
            (block $doneScan
              (loop $lScan
                (br_if $doneScan (i32.ge_u (local.get $r) (local.get $nRuns)))
                (local.set $s (i32.load (i32.add (global.get $c_runList) (i32.mul (local.get $r) (i32.const 8)))))
                (local.set $e (i32.load (i32.add (global.get $c_runList) (i32.add (i32.mul (local.get $r) (i32.const 8)) (i32.const 4)))))
                (if (i32.eq (local.get $s) (i32.const 0))
                  (then (local.set $pa (i32.const -1)) (local.set $pb (i32.const -1)))
                  (else (local.set $pa (call $anchA (i32.sub (local.get $s) (i32.const 1)))) (local.set $pb (call $anchB (i32.sub (local.get $s) (i32.const 1))))))
                (if (i32.eq (local.get $e) (i32.sub (global.get $c_nAnch) (i32.const 1)))
                  (then (local.set $na (global.get $c_nAm)) (local.set $nb (global.get $c_nBm)))
                  (else (local.set $na (call $anchA (i32.add (local.get $e) (i32.const 1)))) (local.set $nb (call $anchB (i32.add (local.get $e) (i32.const 1))))))
                (local.set $cs (call $anchA (local.get $s)))
                (local.set $ds (call $anchB (local.get $s)))
                (local.set $ce (call $anchA (local.get $e)))
                (local.set $de (call $anchB (local.get $e)))
                (local.set $dSplit (i32.add
                  (call $dist (i32.add (local.get $pa) (i32.const 1)) (local.get $cs) (i32.add (local.get $pb) (i32.const 1)) (local.get $ds))
                  (call $dist (i32.add (local.get $ce) (i32.const 1)) (local.get $na) (i32.add (local.get $de) (i32.const 1)) (local.get $nb))))
                (if (i32.eqz (local.get $dSplit))
                  (then (local.set $r (i32.add (local.get $r) (i32.const 1))) (br $lScan)))
                (local.set $dMerged (call $dist (i32.add (local.get $pa) (i32.const 1)) (local.get $na) (i32.add (local.get $pb) (i32.const 1)) (local.get $nb)))
                (if (i32.or (i32.lt_s (local.get $dMerged) (local.get $dSplit))
                            (i32.and (i32.eq (local.get $dMerged) (local.get $dSplit))
                                     (call $mergedSacrificesRun (local.get $pa) (local.get $na) (local.get $pb) (local.get $nb)
                                       (local.get $cs) (local.get $ce) (local.get $ds) (local.get $de))))
                  (then
                    (call $spliceAnchors (local.get $s) (local.get $e))
                    (local.set $drops (i32.add (local.get $drops) (i32.add (i32.sub (local.get $e) (local.get $s)) (i32.const 1))))
                    (local.set $anyDrop (i32.const 1))
                    (local.set $droppedInPass (i32.const 1))
                    (br $doneScan)))
                (local.set $r (i32.add (local.get $r) (i32.const 1)))
                (br $lScan)))
            (br $lP2)))
        ;; ---- Phase 3: cluster re-solve between safe boundaries. ----
        (local.set $droppedInPass (i32.const 1))
        (local.set $passGuard (i32.const 0))
        (block $doneP3
          (loop $lP3
            (br_if $doneP3 (i32.eqz (local.get $droppedInPass)))
            (br_if $doneP3 (i32.ge_u (local.get $passGuard) (i32.const 50)))
            (local.set $passGuard (i32.add (local.get $passGuard) (i32.const 1)))
            (local.set $droppedInPass (i32.const 0))
            (local.set $nRuns (call $runsOf))
            ;; Safe boundaries: long runs (len >= 8) whose neighbouring
            ;; segments are small (<= 16). Collect their indices into the
            ;; front of $c_runList (reuse it as the safe-runs list).
            (local.set $nSafe (i32.const 0))
            (local.set $r (i32.const 0))
            (block $doneSafe
              (loop $lSafe
                (br_if $doneSafe (i32.ge_u (local.get $r) (local.get $nRuns)))
                (local.set $s (i32.load (i32.add (global.get $c_runList) (i32.mul (local.get $r) (i32.const 8)))))
                (local.set $e (i32.load (i32.add (global.get $c_runList) (i32.add (i32.mul (local.get $r) (i32.const 8)) (i32.const 4)))))
                (if (i32.and (i32.ge_u (i32.add (i32.sub (local.get $e) (local.get $s)) (i32.const 1)) (i32.const 8))
                             (i32.and (i32.le_s (call $segD (i32.sub (local.get $s) (i32.const 1))) (i32.const 16))
                                      (i32.le_s (call $segD (local.get $e)) (i32.const 16))))
                  (then
                    (i32.store (i32.add (global.get $c_runList) (i32.mul (local.get $nSafe) (i32.const 8))) (local.get $s))
                    (i32.store (i32.add (global.get $c_runList) (i32.add (i32.mul (local.get $nSafe) (i32.const 8)) (i32.const 4))) (local.get $e))
                    (local.set $nSafe (i32.add (local.get $nSafe) (i32.const 1)))))
                (local.set $r (i32.add (local.get $r) (i32.const 1)))
                (br $lSafe)))
            ;; Clusters are the anchor ranges between consecutive safe runs.
            (local.set $li (i32.const 0))
            (block $doneCl
              (loop $lCl
                (br_if $doneCl (i32.gt_u (local.get $li) (local.get $nSafe)))
                (if (i32.eq (local.get $li) (i32.const 0))
                  (then (local.set $p (i32.const -1)))
                  (else (local.set $p (i32.load (i32.add (global.get $c_runList)
                    (i32.add (i32.mul (i32.sub (local.get $li) (i32.const 1)) (i32.const 8)) (i32.const 4)))))))
                (if (i32.eq (local.get $li) (local.get $nSafe))
                  (then (local.set $q2 (global.get $c_nAnch)))
                  (else (local.set $q2 (i32.load (i32.add (global.get $c_runList) (i32.mul (local.get $li) (i32.const 8)))))))
                (local.set $s (i32.add (local.get $p) (i32.const 1)))
                (local.set $e (i32.sub (local.get $q2) (i32.const 1)))
                (if (i32.le_s (local.get $s) (local.get $e))
                  (then
                    (local.set $dCluster (i32.const 0))
                    (local.set $k (local.get $p))
                    (block $doneSum
                      (loop $lSum
                        (br_if $doneSum (i32.ge_s (local.get $k) (local.get $q2)))
                        (local.set $dCluster (i32.add (local.get $dCluster) (call $segD (local.get $k))))
                        (local.set $k (i32.add (local.get $k) (i32.const 1)))
                        (br $lSum)))
                    (if (i32.ne (local.get $dCluster) (i32.const 0))
                      (then
                        (if (i32.lt_s (local.get $p) (i32.const 0))
                          (then (local.set $pa (i32.const -1)) (local.set $pb (i32.const -1)))
                          (else (local.set $pa (call $anchA (local.get $p))) (local.set $pb (call $anchB (local.get $p)))))
                        (if (i32.ge_u (local.get $q2) (global.get $c_nAnch))
                          (then (local.set $na (global.get $c_nAm)) (local.set $nb (global.get $c_nBm)))
                          (else (local.set $na (call $anchA (local.get $q2))) (local.set $nb (call $anchB (local.get $q2)))))
                        (local.set $dResolved (call $dist (i32.add (local.get $pa) (i32.const 1)) (local.get $na)
                          (i32.add (local.get $pb) (i32.const 1)) (local.get $nb)))
                        (if (i32.lt_s (local.get $dResolved) (local.get $dCluster))
                          (then
                            (call $spliceAnchors (local.get $s) (local.get $e))
                            (local.set $drops (i32.add (local.get $drops) (i32.add (i32.sub (local.get $e) (local.get $s)) (i32.const 1))))
                            (local.set $anyDrop (i32.const 1))
                            (local.set $droppedInPass (i32.const 1))
                            (br $doneCl)))))))
                (local.set $li (i32.add (local.get $li) (i32.const 1)))
                (br $lCl)))
            (br $lP3)))
        (br $lOuter)))
    (local.get $drops))

  ;; ---- segment solve + format ---------------------------------------------
  (global $c_changes (mut i32) (i32.const 0))
  (global $c_nChanges (mut i32) (i32.const 0))
  (global $c_hunks (mut i32) (i32.const 0))
  (global $c_nHunks (mut i32) (i32.const 0))
  (global $c_patchLen (mut i32) (i32.const 0))
  (global $c_consts (mut i32) (i32.const 0))
  ;; Append a run to the global runs array, merging with the last run when
  ;; the kind matches. Returns the new run count.
  (func $pushRun (param $kind i32) (param $count i32) (result i32)
    (local $n i32) (local $last i32)
    (local.set $n (global.get $c_nRuns))
    (if (i32.le_s (local.get $count) (i32.const 0)) (then (return (local.get $n))))
    (if (i32.gt_u (local.get $n) (i32.const 0))
      (then
        (local.set $last (i32.add (global.get $c_runs) (i32.mul (i32.sub (local.get $n) (i32.const 1)) (i32.const 8))))
        (if (i32.eq (i32.load (local.get $last)) (local.get $kind))
          (then
            (i32.store (i32.add (local.get $last) (i32.const 4))
              (i32.add (i32.load (i32.add (local.get $last) (i32.const 4))) (local.get $count)))
            (return (local.get $n))))))
    (if (i32.ge_u (local.get $n) (global.get $c_runsCap))
      (then (global.set $err (i32.const 1)) (return (local.get $n))))
    (i32.store (i32.add (global.get $c_runs) (i32.mul (local.get $n) (i32.const 8))) (local.get $kind))
    (i32.store (i32.add (global.get $c_runs) (i32.add (i32.mul (local.get $n) (i32.const 8)) (i32.const 4))) (local.get $count))
    (global.set $c_nRuns (i32.add (local.get $n) (i32.const 1)))
    (i32.add (local.get $n) (i32.const 1)))
  ;; Solve each inter-anchor segment with exact Myers and concatenate the
  ;; runs (anchors contribute one KEEP each). Returns 0 on success, -1 when
  ;; a segment is too big (the caller falls back to solve.js).
  (func $solveSegments (result i32)
    (local $pa i32) (local $pb i32) (local $a0 i32) (local $a1 i32) (local $b0 i32) (local $b1 i32)
    (local $i i32) (local $n i32) (local $maxSeg i32) (local $prod i32) (local $r i32)
    (global.set $c_nRuns (i32.const 0))
    (if (i32.gt_u (global.get $c_prefix) (i32.const 0))
      (then (drop (call $pushRun (i32.const 0) (global.get $c_prefix)))))
    ;; Largest segment product (fallback gate, same as the JS entry).
    (local.set $maxSeg (i32.const 0))
    (local.set $pa (i32.const -1))
    (local.set $pb (i32.const -1))
    (local.set $i (i32.const 0))
    (block $doneM
      (loop $lM
        (br_if $doneM (i32.ge_u (local.get $i) (global.get $c_nAnch)))
        (local.set $a1 (call $anchA (local.get $i)))
        (local.set $b1 (call $anchB (local.get $i)))
        (local.set $prod (i32.mul (i32.add (i32.sub (local.get $a1) (local.get $pa)) (i32.const 1))
          (i32.add (i32.sub (local.get $b1) (local.get $pb)) (i32.const 1))))
        (if (i32.gt_u (local.get $prod) (local.get $maxSeg)) (then (local.set $maxSeg (local.get $prod))))
        (local.set $pa (local.get $a1))
        (local.set $pb (local.get $b1))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $lM)))
    (local.set $prod (i32.mul (i32.add (i32.sub (global.get $c_nAm) (local.get $pa)) (i32.const 1))
      (i32.add (i32.sub (global.get $c_nBm) (local.get $pb)) (i32.const 1))))
    (if (i32.gt_u (local.get $prod) (local.get $maxSeg)) (then (local.set $maxSeg (local.get $prod))))
    (if (i32.gt_u (local.get $maxSeg) (i32.const 400000))
      (then (global.set $err (i32.const 1)) (return (i32.const -1))))
    ;; Solve the segments.
    (local.set $pa (i32.const -1))
    (local.set $pb (i32.const -1))
    (local.set $i (i32.const 0))
    (block $doneS
      (loop $lS
        (br_if $doneS (i32.ge_u (local.get $i) (global.get $c_nAnch)))
        (local.set $a0 (i32.add (local.get $pa) (i32.const 1)))
        (local.set $a1 (call $anchA (local.get $i)))
        (local.set $b0 (i32.add (local.get $pb) (i32.const 1)))
        (local.set $b1 (call $anchB (local.get $i)))
        (local.set $n (call $editRunsExact (local.get $a0) (local.get $a1) (local.get $b0) (local.get $b1)))
        (if (i32.lt_s (local.get $n) (i32.const 0)) (then (return (i32.const -1))))
        (local.set $r (i32.const 0))
        (block $doneApp
          (loop $lApp
            (br_if $doneApp (i32.ge_u (local.get $r) (local.get $n)))
            (drop (call $pushRun
              (i32.load (i32.add (global.get $c_tmpRuns) (i32.mul (local.get $r) (i32.const 8))))
              (i32.load (i32.add (global.get $c_tmpRuns) (i32.add (i32.mul (local.get $r) (i32.const 8)) (i32.const 4))))))
            (local.set $r (i32.add (local.get $r) (i32.const 1)))
            (br $lApp)))
        (drop (call $pushRun (i32.const 0) (i32.const 1)))
        (local.set $pa (local.get $a1))
        (local.set $pb (local.get $b1))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $lS)))
    (local.set $a0 (i32.add (local.get $pa) (i32.const 1)))
    (local.set $b0 (i32.add (local.get $pb) (i32.const 1)))
    (local.set $n (call $editRunsExact (local.get $a0) (global.get $c_nAm) (local.get $b0) (global.get $c_nBm)))
    (if (i32.lt_s (local.get $n) (i32.const 0)) (then (return (i32.const -1))))
    (local.set $r (i32.const 0))
    (block $doneApp2
      (loop $lApp2
        (br_if $doneApp2 (i32.ge_u (local.get $r) (local.get $n)))
        (drop (call $pushRun
          (i32.load (i32.add (global.get $c_tmpRuns) (i32.mul (local.get $r) (i32.const 8))))
          (i32.load (i32.add (global.get $c_tmpRuns) (i32.add (i32.mul (local.get $r) (i32.const 8)) (i32.const 4))))))
        (local.set $r (i32.add (local.get $r) (i32.const 1)))
        (br $lApp2)))
    (if (i32.gt_u (global.get $c_suffix) (i32.const 0))
      (then (drop (call $pushRun (i32.const 0) (global.get $c_suffix)))))
    (i32.const 0))
  ;; Write one raw line (unescaped) to the patch, prefixed by $op.
  ;; Returns the new output pointer. Appends "\n%\n" when the unescaped
  ;; line does not end with a newline.
  (func $writeLine (param $dst i32) (param $op i32) (param $src i32) (param $len i32) (result i32)
    (local $o i32) (local $start i32) (local $ulen i32)
    (i32.store8 (local.get $dst) (local.get $op))
    (local.set $start (i32.add (local.get $dst) (i32.const 1)))
    (local.set $o (call $unescape (local.get $start) (local.get $src) (local.get $len)))
    (local.set $ulen (i32.sub (local.get $o) (local.get $start)))
    (if (i32.or (i32.eqz (local.get $ulen))
                (i32.ne (i32.load8_u (i32.sub (local.get $o) (i32.const 1))) (i32.const 10)))
      (then
        (i32.store8 (local.get $o) (i32.const 10))
        (i32.store8 (i32.add (local.get $o) (i32.const 1)) (i32.const 0x25))
        (i32.store8 (i32.add (local.get $o) (i32.const 2)) (i32.const 10))
        (local.set $o (i32.add (local.get $o) (i32.const 3)))))
    (local.get $o))
  ;; Format the patch for the current runs into $dst. Returns the length,
  ;; or -1 on error. Mirrors the oracle's formatPatch exactly.
  (func $formatPatch (param $dst i32) (result i32)
    (local $o i32) (local $p i32) (local $deleted i32) (local $inserted i32)
    (local $i i32) (local $kind i32) (local $count i32) (local $c i32)
    (local $last i32) (local $prevEnd i32)
    (local $h i32) (local $first i32) (local $lastCh i32)
    (local $oldStart i32) (local $newStart i32) (local $after i32)
    (local $oldEnd i32) (local $newEnd i32) (local $at i32) (local $j i32)
    (local $out i32) (local $co i32) (local $cp i32) (local $cd i32) (local $ci i32)
    (local $src i32) (local $len i32)
    (global.set $c_nChanges (i32.const 0))
    (global.set $c_nHunks (i32.const 0))
    (local.set $o (i32.const 0))
    (local.set $p (i32.const 0))
    (local.set $deleted (i32.const 0))
    (local.set $inserted (i32.const 0))
    (local.set $i (i32.const 0))
    (block $doneRuns
      (loop $lRuns
        (br_if $doneRuns (i32.ge_u (local.get $i) (global.get $c_nRuns)))
        (local.set $kind (i32.load (i32.add (global.get $c_runs) (i32.mul (local.get $i) (i32.const 8)))))
        (local.set $count (i32.load (i32.add (global.get $c_runs) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4)))))
        (if (i32.eqz (local.get $kind))
          (then
            (local.set $o (i32.add (local.get $o) (local.get $count)))
            (local.set $p (i32.add (local.get $p) (local.get $count))))
          (else
            (if (i32.or (i32.eqz (global.get $c_nChanges))
                        (i32.or
                          (i32.ne (i32.add
                            (i32.load (i32.add (global.get $c_changes) (i32.mul (i32.sub (global.get $c_nChanges) (i32.const 1)) (i32.const 16))))
                            (i32.load (i32.add (global.get $c_changes) (i32.add (i32.mul (i32.sub (global.get $c_nChanges) (i32.const 1)) (i32.const 16)) (i32.const 8)))))
                            (local.get $o))
                          (i32.ne (i32.add
                            (i32.load (i32.add (global.get $c_changes) (i32.add (i32.mul (i32.sub (global.get $c_nChanges) (i32.const 1)) (i32.const 16)) (i32.const 4))))
                            (i32.load (i32.add (global.get $c_changes) (i32.add (i32.mul (i32.sub (global.get $c_nChanges) (i32.const 1)) (i32.const 16)) (i32.const 12)))))
                            (local.get $p))))
              (then
                (if (i32.ge_u (global.get $c_nChanges) (i32.const 8192))
                  (then (global.set $err (i32.const 1)) (return (i32.const -1))))
                (local.set $c (i32.add (global.get $c_changes) (i32.mul (global.get $c_nChanges) (i32.const 16))))
                (i32.store (local.get $c) (local.get $o))
                (i32.store (i32.add (local.get $c) (i32.const 4)) (local.get $p))
                (i32.store (i32.add (local.get $c) (i32.const 8)) (i32.const 0))
                (i32.store (i32.add (local.get $c) (i32.const 12)) (i32.const 0))
                (global.set $c_nChanges (i32.add (global.get $c_nChanges) (i32.const 1)))))
            (local.set $last (i32.add (global.get $c_changes) (i32.mul (i32.sub (global.get $c_nChanges) (i32.const 1)) (i32.const 16))))
            (if (i32.eq (local.get $kind) (i32.const 1))
              (then
                (i32.store (i32.add (local.get $last) (i32.const 8))
                  (i32.add (i32.load (i32.add (local.get $last) (i32.const 8))) (local.get $count)))
                (local.set $o (i32.add (local.get $o) (local.get $count)))
                (local.set $deleted (i32.add (local.get $deleted) (local.get $count))))
              (else
                (i32.store (i32.add (local.get $last) (i32.const 12))
                  (i32.add (i32.load (i32.add (local.get $last) (i32.const 12))) (local.get $count)))
                (local.set $p (i32.add (local.get $p) (local.get $count)))
                (local.set $inserted (i32.add (local.get $inserted) (local.get $count)))))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $lRuns)))
    ;; Group changes into hunks (merge when <= 6 kept lines apart).
    (local.set $prevEnd (i32.const -1000000))
    (local.set $i (i32.const 0))
    (block $doneHunks
      (loop $lHunks
        (br_if $doneHunks (i32.ge_u (local.get $i) (global.get $c_nChanges)))
        (local.set $c (i32.add (global.get $c_changes) (i32.mul (local.get $i) (i32.const 16))))
        (local.set $co (i32.load (local.get $c)))
        (local.set $cd (i32.load (i32.add (local.get $c) (i32.const 8))))
        (if (i32.or (i32.eqz (global.get $c_nHunks))
                    (i32.gt_s (i32.sub (local.get $co) (local.get $prevEnd)) (i32.const 6)))
          (then
            (if (i32.ge_u (global.get $c_nHunks) (i32.const 8192))
              (then (global.set $err (i32.const 1)) (return (i32.const -1))))
            (i32.store (i32.add (global.get $c_hunks) (i32.mul (global.get $c_nHunks) (i32.const 8))) (local.get $i))
            (i32.store (i32.add (global.get $c_hunks) (i32.add (i32.mul (global.get $c_nHunks) (i32.const 8)) (i32.const 4))) (local.get $i))
            (global.set $c_nHunks (i32.add (global.get $c_nHunks) (i32.const 1))))
          (else
            (i32.store (i32.add (global.get $c_hunks)
              (i32.add (i32.mul (i32.sub (global.get $c_nHunks) (i32.const 1)) (i32.const 8)) (i32.const 4))) (local.get $i))))
        (local.set $prevEnd (i32.add (local.get $co) (local.get $cd)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $lHunks)))
    ;; Write the header.
    (local.set $out (local.get $dst))
    (local.set $out (call $writeStr (local.get $out) (global.get $c_consts) (i32.const 19)))
    (local.set $out (call $writeU32 (local.get $out) (global.get $c_nA)))
    (local.set $out (call $writeStr (local.get $out) (i32.add (global.get $c_consts) (i32.const 19)) (i32.const 5)))
    (local.set $out (call $writeU32 (local.get $out) (global.get $c_nB)))
    (local.set $out (call $writeStr (local.get $out) (i32.add (global.get $c_consts) (i32.const 24)) (i32.const 7)))
    (local.set $out (call $writeU32 (local.get $out) (global.get $c_nHunks)))
    (local.set $out (call $writeStr (local.get $out) (i32.add (global.get $c_consts) (i32.const 31)) (i32.const 9)))
    (local.set $out (call $writeU32 (local.get $out) (local.get $deleted)))
    (local.set $out (call $writeStr (local.get $out) (i32.add (global.get $c_consts) (i32.const 40)) (i32.const 10)))
    (local.set $out (call $writeU32 (local.get $out) (local.get $inserted)))
    (i32.store8 (local.get $out) (i32.const 10))
    (local.set $out (i32.add (local.get $out) (i32.const 1)))
    ;; Write each hunk.
    (local.set $h (i32.const 0))
    (block $doneWH
      (loop $lWH
        (br_if $doneWH (i32.ge_u (local.get $h) (global.get $c_nHunks)))
        (local.set $first (i32.load (i32.add (global.get $c_hunks) (i32.mul (local.get $h) (i32.const 8)))))
        (local.set $lastCh (i32.load (i32.add (global.get $c_hunks) (i32.add (i32.mul (local.get $h) (i32.const 8)) (i32.const 4)))))
        (local.set $c (i32.add (global.get $c_changes) (i32.mul (local.get $first) (i32.const 16))))
        (local.set $co (i32.load (local.get $c)))
        (local.set $cp (i32.load (i32.add (local.get $c) (i32.const 4))))
        (local.set $oldStart (i32.sub (local.get $co) (i32.const 3)))
        (if (i32.lt_s (local.get $oldStart) (i32.const 0)) (then (local.set $oldStart (i32.const 0))))
        (local.set $newStart (i32.sub (local.get $cp) (i32.sub (local.get $co) (local.get $oldStart))))
        (local.set $c (i32.add (global.get $c_changes) (i32.mul (local.get $lastCh) (i32.const 16))))
        (local.set $co (i32.load (local.get $c)))
        (local.set $cp (i32.load (i32.add (local.get $c) (i32.const 4))))
        (local.set $cd (i32.load (i32.add (local.get $c) (i32.const 8))))
        (local.set $ci (i32.load (i32.add (local.get $c) (i32.const 12))))
        (local.set $after (i32.sub (global.get $c_nA) (i32.add (local.get $co) (local.get $cd))))
        (if (i32.gt_s (local.get $after) (i32.const 3)) (then (local.set $after (i32.const 3))))
        (local.set $oldEnd (i32.add (i32.add (local.get $co) (local.get $cd)) (local.get $after)))
        (local.set $newEnd (i32.add (i32.add (local.get $cp) (local.get $ci)) (local.get $after)))
        ;; "@ os ol ns nl\n"
        (i32.store8 (local.get $out) (i32.const 0x40))
        (i32.store8 (i32.add (local.get $out) (i32.const 1)) (i32.const 0x20))
        (local.set $out (i32.add (local.get $out) (i32.const 2)))
        (local.set $out (call $writeU32 (local.get $out) (i32.add (local.get $oldStart) (i32.const 1))))
        (i32.store8 (local.get $out) (i32.const 0x20))
        (local.set $out (i32.add (local.get $out) (i32.const 1)))
        (local.set $out (call $writeU32 (local.get $out) (i32.sub (local.get $oldEnd) (local.get $oldStart))))
        (i32.store8 (local.get $out) (i32.const 0x20))
        (local.set $out (i32.add (local.get $out) (i32.const 1)))
        (local.set $out (call $writeU32 (local.get $out) (i32.add (local.get $newStart) (i32.const 1))))
        (i32.store8 (local.get $out) (i32.const 0x20))
        (local.set $out (i32.add (local.get $out) (i32.const 1)))
        (local.set $out (call $writeU32 (local.get $out) (i32.sub (local.get $newEnd) (local.get $newStart))))
        (i32.store8 (local.get $out) (i32.const 10))
        (local.set $out (i32.add (local.get $out) (i32.const 1)))
        ;; Hunk lines.
        (local.set $at (local.get $oldStart))
        (local.set $i (local.get $first))
        (block $doneHC
          (loop $lHC
            (br_if $doneHC (i32.gt_u (local.get $i) (local.get $lastCh)))
            (local.set $c (i32.add (global.get $c_changes) (i32.mul (local.get $i) (i32.const 16))))
            (local.set $co (i32.load (local.get $c)))
            (local.set $cp (i32.load (i32.add (local.get $c) (i32.const 4))))
            (local.set $cd (i32.load (i32.add (local.get $c) (i32.const 8))))
            (local.set $ci (i32.load (i32.add (local.get $c) (i32.const 12))))
            (block $doneCtx
              (loop $lCtx
                (br_if $doneCtx (i32.ge_u (local.get $at) (local.get $co)))
                (local.set $src (i32.load (i32.add (global.get $c_startsA) (i32.mul (local.get $at) (i32.const 4)))))
                (local.set $len (i32.sub
                  (i32.load (i32.add (global.get $c_startsA) (i32.mul (i32.add (local.get $at) (i32.const 1)) (i32.const 4))))
                  (local.get $src)))
                (local.set $out (call $writeLine (local.get $out) (i32.const 0x3D) (local.get $src) (local.get $len)))
                (local.set $at (i32.add (local.get $at) (i32.const 1)))
                (br $lCtx)))
            (local.set $j (i32.const 0))
            (block $doneDel
              (loop $lDel
                (br_if $doneDel (i32.ge_u (local.get $j) (local.get $cd)))
                (local.set $src (i32.load (i32.add (global.get $c_startsA) (i32.mul (i32.add (local.get $co) (local.get $j)) (i32.const 4)))))
                (local.set $len (i32.sub
                  (i32.load (i32.add (global.get $c_startsA) (i32.mul (i32.add (i32.add (local.get $co) (local.get $j)) (i32.const 1)) (i32.const 4))))
                  (local.get $src)))
                (local.set $out (call $writeLine (local.get $out) (i32.const 0x2D) (local.get $src) (local.get $len)))
                (local.set $j (i32.add (local.get $j) (i32.const 1)))
                (br $lDel)))
            (local.set $j (i32.const 0))
            (block $doneIns
              (loop $lIns
                (br_if $doneIns (i32.ge_u (local.get $j) (local.get $ci)))
                (local.set $src (i32.load (i32.add (global.get $c_startsB) (i32.mul (i32.add (local.get $cp) (local.get $j)) (i32.const 4)))))
                (local.set $len (i32.sub
                  (i32.load (i32.add (global.get $c_startsB) (i32.mul (i32.add (i32.add (local.get $cp) (local.get $j)) (i32.const 1)) (i32.const 4))))
                  (local.get $src)))
                (local.set $out (call $writeLine (local.get $out) (i32.const 0x2B) (local.get $src) (local.get $len)))
                (local.set $j (i32.add (local.get $j) (i32.const 1)))
                (br $lIns)))
            (local.set $at (i32.add (local.get $co) (local.get $cd)))
            (local.set $i (i32.add (local.get $i) (i32.const 1)))
            (br $lHC)))
        (block $doneTail
          (loop $lTail
            (br_if $doneTail (i32.ge_u (local.get $at) (local.get $oldEnd)))
            (local.set $src (i32.load (i32.add (global.get $c_startsA) (i32.mul (local.get $at) (i32.const 4)))))
            (local.set $len (i32.sub
              (i32.load (i32.add (global.get $c_startsA) (i32.mul (i32.add (local.get $at) (i32.const 1)) (i32.const 4))))
              (local.get $src)))
            (local.set $out (call $writeLine (local.get $out) (i32.const 0x3D) (local.get $src) (local.get $len)))
            (local.set $at (i32.add (local.get $at) (i32.const 1)))
            (br $lTail)))
        (local.set $h (i32.add (local.get $h) (i32.const 1)))
        (br $lWH)))
    (i32.sub (local.get $out) (local.get $dst)))
  ;; Copy a constant byte string (at absolute address $src, length $n) to
  ;; $dst. Returns the new dst.
  (func $writeStr (param $dst i32) (param $src i32) (param $n i32) (result i32)
    (call $memcpy (local.get $dst) (local.get $src) (local.get $n))
    (i32.add (local.get $dst) (local.get $n)))
  ;; Diff one case (raw JSON string ranges). Returns the persistent patch
  ;; pointer, or 0 on error. The length is left in $c_patchLen.
  (func $diffCase (param $oldStart i32) (param $oldEnd i32) (param $newStart i32) (param $newEnd i32) (result i32)
    (local $nA i32) (local $nB i32) (local $rawA i32) (local $rawB i32)
    (local $patchBuf i32) (local $patchBound i32) (local $patchLen i32) (local $pptr i32)
    (call $sreset)
    (global.set $err (i32.const 0))
    ;; Tokenize both strings (count first, then fill).
    (local.set $nA (call $scanLines (local.get $oldStart) (local.get $oldEnd) (i32.const 0)))
    (local.set $nB (call $scanLines (local.get $newStart) (local.get $newEnd) (i32.const 0)))
    (global.set $c_nA (local.get $nA))
    (global.set $c_nB (local.get $nB))
    (global.set $c_startsA (call $salloc (i32.mul (i32.add (local.get $nA) (i32.const 1)) (i32.const 4))))
    (global.set $c_startsB (call $salloc (i32.mul (i32.add (local.get $nB) (i32.const 1)) (i32.const 4))))
    (if (i32.or (i32.eqz (global.get $c_startsA)) (i32.eqz (global.get $c_startsB)))
      (then (return (i32.const 0))))
    (drop (call $scanLines (local.get $oldStart) (local.get $oldEnd) (global.get $c_startsA)))
    (drop (call $scanLines (local.get $newStart) (local.get $newEnd) (global.get $c_startsB)))
    (if (i32.ne (call $internAll) (i32.const 0)) (then (return (i32.const 0))))
    (call $trim)
    ;; Fixed per-case scratch.
    (global.set $c_dist0 (call $salloc (i32.mul (i32.add (i32.add (global.get $c_nAm) (global.get $c_nBm)) (i32.const 2)) (i32.const 4))))
    (global.set $c_dist1 (call $salloc (i32.mul (i32.add (i32.add (global.get $c_nAm) (global.get $c_nBm)) (i32.const 2)) (i32.const 4))))
    (global.set $c_vtArena (call $salloc (i32.const 4000000)))
    (global.set $c_vtCap (i32.const 1000000))
    (global.set $c_tmpRuns (call $salloc (i32.const 65536)))
    (global.set $c_tmpRunsCap (i32.const 8192))
    (global.set $c_runs (call $salloc (i32.const 262144)))
    (global.set $c_runsCap (i32.const 32768))
    (global.set $c_changes (call $salloc (i32.const 131072)))
    (global.set $c_hunks (call $salloc (i32.const 65536)))
    (if (i32.or (i32.or (i32.eqz (global.get $c_dist0)) (i32.eqz (global.get $c_dist1)))
                (i32.or (i32.eqz (global.get $c_vtArena)) (i32.eqz (global.get $c_tmpRuns))))
      (then (return (i32.const 0))))
    (if (i32.or (i32.or (i32.eqz (global.get $c_runs)) (i32.eqz (global.get $c_changes))) (i32.eqz (global.get $c_hunks)))
      (then (return (i32.const 0))))
    (if (i32.ne (call $buildAnchors) (i32.const 0)) (then (return (i32.const 0))))
    ;; Repair scratch (sized by the candidate count).
    (global.set $c_runList (call $salloc (i32.mul (i32.add (global.get $c_nCand) (i32.const 1)) (i32.const 8))))
    (global.set $c_queue (call $salloc (i32.mul (i32.add (global.get $c_nCand) (i32.const 1)) (i32.const 4))))
    (global.set $c_inWork (call $salloc (i32.add (global.get $c_nCand) (i32.const 1))))
    (if (i32.or (i32.or (i32.eqz (global.get $c_runList)) (i32.eqz (global.get $c_queue))) (i32.eqz (global.get $c_inWork)))
      (then (return (i32.const 0))))
    (drop (call $repair))
    (if (global.get $err) (then (return (i32.const 0))))
    (if (i32.ne (call $solveSegments) (i32.const 0)) (then (return (i32.const 0))))
    ;; Patch buffer (scratch), then format.
    (local.set $rawA (i32.sub (local.get $oldEnd) (local.get $oldStart)))
    (local.set $rawB (i32.sub (local.get $newEnd) (local.get $newStart)))
    (local.set $patchBound (i32.add (i32.add (local.get $rawA) (local.get $rawB))
      (i32.add (i32.mul (i32.const 32) (i32.add (local.get $nA) (local.get $nB))) (i32.const 1024))))
    (local.set $patchBuf (call $salloc (local.get $patchBound)))
    (if (i32.eqz (local.get $patchBuf)) (then (return (i32.const 0))))
    (local.set $patchLen (call $formatPatch (local.get $patchBuf)))
    (if (i32.lt_s (local.get $patchLen) (i32.const 0)) (then (return (i32.const 0))))
    (if (i32.gt_u (local.get $patchLen) (local.get $patchBound)) (then (return (i32.const 0))))
    ;; Persist the patch.
    (local.set $pptr (call $palloc (local.get $patchLen)))
    (if (i32.eqz (local.get $pptr)) (then (return (i32.const 0))))
    (call $memcpy (local.get $pptr) (local.get $patchBuf) (local.get $patchLen))
    (global.set $c_patchLen (local.get $patchLen))
    (local.get $pptr))
  ;; Entry point: diff every case in the raw JSON at [ptr, ptr+len).
  ;; Returns the results-table pointer ([count][ptr,len]...), or 0 on error.
  (func (export "diffAll") (param $ptr i32) (param $len i32) (result i32)
    (local $end i32) (local $pos i32) (local $q i32) (local $q2 i32)
    (local $oldStart i32) (local $oldEnd i32) (local $newStart i32) (local $newEnd i32)
    (local $count i32) (local $pairs i32) (local $pptr i32) (local $table i32) (local $i i32)
    (global.set $err (i32.const 0))
    (global.set $memEnd (i32.mul (memory.size) (i32.const 65536)))
    (global.set $pheap (i32.and (i32.add (local.get $len) (i32.const 7)) (i32.const -8)))
    (global.set $sbase (i32.add (global.get $pheap) (i32.const 8388608)))
    (if (i32.ge_u (global.get $sbase) (global.get $memEnd)) (then (return (i32.const 0))))
    ;; Header-fragment constants live in the persistent region (before any
    ;; patch), so the input copy and case scratch can never clobber them.
    (global.set $c_consts (call $palloc (i32.const 64)))
    (if (i32.eqz (global.get $c_consts)) (then (return (i32.const 0))))
    (call $initConsts)
    (local.set $end (i32.add (local.get $ptr) (local.get $len)))
    (local.set $pos (local.get $ptr))
    (local.set $count (i32.const 0))
    ;; Pairs array (persistent, across cases): 1024 pairs max. Must be
    ;; $palloc: $diffCase resets the scratch heap, which would clobber a
    ;; scratch pairs array.
    (local.set $pairs (call $palloc (i32.const 8192)))
    (if (i32.eqz (local.get $pairs)) (then (return (i32.const 0))))
    (block $doneCases
      (loop $lCases
        ;; Find the next "old" string.
        (local.set $oldStart (i32.const -1))
        (block $doneOld
          (loop $lOld
            (local.set $q (call $findByte (local.get $pos) (local.get $end) (i32.const 0x22)))
            (br_if $doneOld (i32.eq (local.get $q) (i32.const -1)))
            (if (i32.and (i32.le_u (i32.add (local.get $q) (i32.const 7)) (local.get $end))
                         (i32.and
                           (i32.and (i32.eq (i32.load8_u (i32.add (local.get $q) (i32.const 1))) (i32.const 0x6F))
                                    (i32.eq (i32.load8_u (i32.add (local.get $q) (i32.const 2))) (i32.const 0x6C)))
                           (i32.and
                             (i32.and (i32.eq (i32.load8_u (i32.add (local.get $q) (i32.const 3))) (i32.const 0x64))
                                      (i32.eq (i32.load8_u (i32.add (local.get $q) (i32.const 4))) (i32.const 0x22)))
                             (i32.and (i32.eq (i32.load8_u (i32.add (local.get $q) (i32.const 5))) (i32.const 0x3A))
                                      (i32.eq (i32.load8_u (i32.add (local.get $q) (i32.const 6))) (i32.const 0x22))))))
              (then
                (local.set $oldStart (i32.add (local.get $q) (i32.const 7)))
                (local.set $oldEnd (call $stringEnd (local.get $oldStart) (local.get $end)))
                (if (i32.eq (local.get $oldEnd) (i32.const -1)) (then (return (i32.const 0))))
                (local.set $pos (i32.add (local.get $oldEnd) (i32.const 1)))
                (br $doneOld))
              (else
                ;; Some other string: skip it.
                (local.set $q2 (call $stringEnd (i32.add (local.get $q) (i32.const 1)) (local.get $end)))
                (if (i32.eq (local.get $q2) (i32.const -1)) (then (return (i32.const 0))))
                (local.set $pos (i32.add (local.get $q2) (i32.const 1)))
                (br $lOld)))))
        (br_if $doneCases (i32.eq (local.get $oldStart) (i32.const -1)))
        ;; Find the matching "new" string.
        (local.set $newStart (i32.const -1))
        (block $doneNew
          (loop $lNew
            (local.set $q (call $findByte (local.get $pos) (local.get $end) (i32.const 0x22)))
            (br_if $doneNew (i32.eq (local.get $q) (i32.const -1)))
            (if (i32.and (i32.le_u (i32.add (local.get $q) (i32.const 7)) (local.get $end))
                         (i32.and
                           (i32.and (i32.eq (i32.load8_u (i32.add (local.get $q) (i32.const 1))) (i32.const 0x6E))
                                    (i32.eq (i32.load8_u (i32.add (local.get $q) (i32.const 2))) (i32.const 0x65)))
                           (i32.and
                             (i32.and (i32.eq (i32.load8_u (i32.add (local.get $q) (i32.const 3))) (i32.const 0x77))
                                      (i32.eq (i32.load8_u (i32.add (local.get $q) (i32.const 4))) (i32.const 0x22)))
                             (i32.and (i32.eq (i32.load8_u (i32.add (local.get $q) (i32.const 5))) (i32.const 0x3A))
                                      (i32.eq (i32.load8_u (i32.add (local.get $q) (i32.const 6))) (i32.const 0x22))))))
              (then
                (local.set $newStart (i32.add (local.get $q) (i32.const 7)))
                (local.set $newEnd (call $stringEnd (local.get $newStart) (local.get $end)))
                (if (i32.eq (local.get $newEnd) (i32.const -1)) (then (return (i32.const 0))))
                (local.set $pos (i32.add (local.get $newEnd) (i32.const 1)))
                (br $doneNew))
              (else
                (local.set $q2 (call $stringEnd (i32.add (local.get $q) (i32.const 1)) (local.get $end)))
                (if (i32.eq (local.get $q2) (i32.const -1)) (then (return (i32.const 0))))
                (local.set $pos (i32.add (local.get $q2) (i32.const 1)))
                (br $lNew)))))
        (if (i32.eq (local.get $newStart) (i32.const -1)) (then (return (i32.const 0))))
        ;; Diff this case.
        (local.set $pptr (call $diffCase (local.get $oldStart) (local.get $oldEnd) (local.get $newStart) (local.get $newEnd)))
        (if (i32.eqz (local.get $pptr)) (then (return (i32.const 0))))
        (if (i32.ge_u (local.get $count) (i32.const 1024)) (then (return (i32.const 0))))
        (i32.store (i32.add (local.get $pairs) (i32.mul (local.get $count) (i32.const 8))) (local.get $pptr))
        (i32.store (i32.add (local.get $pairs) (i32.add (i32.mul (local.get $count) (i32.const 8)) (i32.const 4))) (global.get $c_patchLen))
        (local.set $count (i32.add (local.get $count) (i32.const 1)))
        (br $lCases)))
    (if (i32.eqz (local.get $count)) (then (return (i32.const 0))))
    ;; Results table (persistent): [count][ptr,len]...
    (local.set $table (call $palloc (i32.add (i32.const 4) (i32.mul (local.get $count) (i32.const 8)))))
    (if (i32.eqz (local.get $table)) (then (return (i32.const 0))))
    (i32.store (local.get $table) (local.get $count))
    (local.set $i (i32.const 0))
    (block $doneT
      (loop $lT
        (br_if $doneT (i32.ge_u (local.get $i) (local.get $count)))
        (i32.store (i32.add (local.get $table) (i32.add (i32.const 4) (i32.mul (local.get $i) (i32.const 8))))
          (i32.load (i32.add (local.get $pairs) (i32.mul (local.get $i) (i32.const 8)))))
        (i32.store (i32.add (local.get $table) (i32.add (i32.const 8) (i32.mul (local.get $i) (i32.const 8))))
          (i32.load (i32.add (local.get $pairs) (i32.add (i32.mul (local.get $i) (i32.const 8)) (i32.const 4)))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $lT)))
    (local.get $table))
  ;; Set up the header-fragment constants at $c_consts (50 bytes):
  ;; "makefun-diff/1 old=" (19), " new=" (5), " hunks=" (7),
  ;; " deleted=" (9), " inserted=" (10).
  (func $initConsts
    (local $b i32)
    (local.set $b (global.get $c_consts))
    (i32.store8 (i32.add (local.get $b) (i32.const 0)) (i32.const 0x6D))
    (i32.store8 (i32.add (local.get $b) (i32.const 1)) (i32.const 0x61))
    (i32.store8 (i32.add (local.get $b) (i32.const 2)) (i32.const 0x6B))
    (i32.store8 (i32.add (local.get $b) (i32.const 3)) (i32.const 0x65))
    (i32.store8 (i32.add (local.get $b) (i32.const 4)) (i32.const 0x66))
    (i32.store8 (i32.add (local.get $b) (i32.const 5)) (i32.const 0x75))
    (i32.store8 (i32.add (local.get $b) (i32.const 6)) (i32.const 0x6E))
    (i32.store8 (i32.add (local.get $b) (i32.const 7)) (i32.const 0x2D))
    (i32.store8 (i32.add (local.get $b) (i32.const 8)) (i32.const 0x64))
    (i32.store8 (i32.add (local.get $b) (i32.const 9)) (i32.const 0x69))
    (i32.store8 (i32.add (local.get $b) (i32.const 10)) (i32.const 0x66))
    (i32.store8 (i32.add (local.get $b) (i32.const 11)) (i32.const 0x66))
    (i32.store8 (i32.add (local.get $b) (i32.const 12)) (i32.const 0x2F))
    (i32.store8 (i32.add (local.get $b) (i32.const 13)) (i32.const 0x31))
    (i32.store8 (i32.add (local.get $b) (i32.const 14)) (i32.const 0x20))
    (i32.store8 (i32.add (local.get $b) (i32.const 15)) (i32.const 0x6F))
    (i32.store8 (i32.add (local.get $b) (i32.const 16)) (i32.const 0x6C))
    (i32.store8 (i32.add (local.get $b) (i32.const 17)) (i32.const 0x64))
    (i32.store8 (i32.add (local.get $b) (i32.const 18)) (i32.const 0x3D))
    (i32.store8 (i32.add (local.get $b) (i32.const 19)) (i32.const 0x20))
    (i32.store8 (i32.add (local.get $b) (i32.const 20)) (i32.const 0x6E))
    (i32.store8 (i32.add (local.get $b) (i32.const 21)) (i32.const 0x65))
    (i32.store8 (i32.add (local.get $b) (i32.const 22)) (i32.const 0x77))
    (i32.store8 (i32.add (local.get $b) (i32.const 23)) (i32.const 0x3D))
    (i32.store8 (i32.add (local.get $b) (i32.const 24)) (i32.const 0x20))
    (i32.store8 (i32.add (local.get $b) (i32.const 25)) (i32.const 0x68))
    (i32.store8 (i32.add (local.get $b) (i32.const 26)) (i32.const 0x75))
    (i32.store8 (i32.add (local.get $b) (i32.const 27)) (i32.const 0x6E))
    (i32.store8 (i32.add (local.get $b) (i32.const 28)) (i32.const 0x6B))
    (i32.store8 (i32.add (local.get $b) (i32.const 29)) (i32.const 0x73))
    (i32.store8 (i32.add (local.get $b) (i32.const 30)) (i32.const 0x3D))
    (i32.store8 (i32.add (local.get $b) (i32.const 31)) (i32.const 0x20))
    (i32.store8 (i32.add (local.get $b) (i32.const 32)) (i32.const 0x64))
    (i32.store8 (i32.add (local.get $b) (i32.const 33)) (i32.const 0x65))
    (i32.store8 (i32.add (local.get $b) (i32.const 34)) (i32.const 0x6C))
    (i32.store8 (i32.add (local.get $b) (i32.const 35)) (i32.const 0x65))
    (i32.store8 (i32.add (local.get $b) (i32.const 36)) (i32.const 0x74))
    (i32.store8 (i32.add (local.get $b) (i32.const 37)) (i32.const 0x65))
    (i32.store8 (i32.add (local.get $b) (i32.const 38)) (i32.const 0x64))
    (i32.store8 (i32.add (local.get $b) (i32.const 39)) (i32.const 0x3D))
    (i32.store8 (i32.add (local.get $b) (i32.const 40)) (i32.const 0x20))
    (i32.store8 (i32.add (local.get $b) (i32.const 41)) (i32.const 0x69))
    (i32.store8 (i32.add (local.get $b) (i32.const 42)) (i32.const 0x6E))
    (i32.store8 (i32.add (local.get $b) (i32.const 43)) (i32.const 0x73))
    (i32.store8 (i32.add (local.get $b) (i32.const 44)) (i32.const 0x65))
    (i32.store8 (i32.add (local.get $b) (i32.const 45)) (i32.const 0x72))
    (i32.store8 (i32.add (local.get $b) (i32.const 46)) (i32.const 0x74))
    (i32.store8 (i32.add (local.get $b) (i32.const 47)) (i32.const 0x65))
    (i32.store8 (i32.add (local.get $b) (i32.const 48)) (i32.const 0x64))
    (i32.store8 (i32.add (local.get $b) (i32.const 49)) (i32.const 0x3D))
    )
)
