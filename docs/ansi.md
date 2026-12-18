# ANSI conformance

Miser is tested against the upstream [ansi-test](https://gitlab.common-lisp.net/ansi-test/ansi-test) suite. The runner, `tools/ansi-test.lisp`, fetches a pinned revision into the ignored `build/ansi-test/` directory; no suite code is vendored. Each test file runs in a separate Miser process. Run the suite with `make ansi-test`, or with `build.bat msvc ansi-test` on Windows.

## Results

- Runtime: `53f22e6`.
- Suite: ansi-test `941290a6`.
- Budget: 60 seconds per file.

**21,821 passed and 50 failed: 99.77% of the 21,871 tests.** The runner attempted all 740 files, with no file-load errors, no crashes, and no file over the budget.

| Chapter | Pass | Fail |
|---|---:|---:|
| symbols | 1,144 | 0 |
| eval-and-compile | 318 | 0 |
| data-and-control-flow | 1,422 | 4 |
| iteration | 836 | 7 |
| objects | 859 | 4 |
| conditions | 671 | 0 |
| cons | 1,882 | 0 |
| arrays | 1,354 | 2 |
| hash-tables | 166 | 0 |
| packages | 499 | 0 |
| numbers | 1,433 | 10 |
| sequences | 3,281 | 3 |
| structures | 1,394 | 0 |
| types-and-classes | 616 | 5 |
| strings | 463 | 1 |
| characters | 259 | 0 |
| pathnames | 214 | 1 |
| files | 87 | 0 |
| streams | 782 | 11 |
| printer | 2,443 | 0 |
| reader | 673 | 0 |
| system-construction | 75 | 2 |
| environment | 210 | 0 |
| misc | 740 | 0 |
| **Total** | **21,821** | **50** |

## Deliberate deviations

These two places depart from the standard on purpose. The runner disables the matching ansi-test notes, so the affected tests are not counted.

- **`(vector nil)` is not a string.** By CLHS, STRING is the union of `(vector c)` over every subtype `c` of CHARACTER, and NIL is such a subtype, so `(make-array 0 :element-type nil)` would be a string. Miser keeps strings to its UTF-8 representations, so STRINGP, the STRING functions and the printer do not treat NIL vectors as strings. The disabled note is `:nil-vectors-are-strings`.
- **MAKE-CONDITION takes only condition type names, not compound type specifiers.** `(make-condition '(or program-error type-error))` signals an error. ansi-test itself marks these tests as a likely problem in the specification. The disabled note is `:make-condition-with-compound-name`.

## Extensions

These go beyond what the standard requires, without contradicting it.

- **Character names.** [CLHS 13.1.7](https://www.lispworks.com/documentation/HyperSpec/Body/13_ag.htm) requires `Newline` and `Space`. Miser also supports all six semi-standard names: `Backspace`, `Tab`, `Linefeed`, `Page`, `Return`, and `Rubout`. The reader and NAME-CHAR additionally accept `Nul`, `Null`, `Bell`, `Bel`, `Bs`, `Lf`, `Vt`, `Ff`, `Cr`, `Escape`, `Esc`, `Sp`, `Delete`, and `Del`, as well as hexadecimal codes in the forms `Uxxxx` and `U+xxxx`. For example, `#\Vt` and `#\U+0B` both denote vertical tab.
- **MAKE-INSTANCE makes conditions.** `(make-instance 'some-condition :initarg value)` calls MAKE-CONDITION when the class is a condition class. The standard leaves this undefined; Coalton's DEFINE-EXCEPTION depends on it.
- **SUBTYPEP accepts undefined types.** When an argument names no type, as when a macro asks about a type that its own file defines later, SUBTYPEP returns `NIL, NIL` unless the answer does not depend on that type, as for `(subtypep 'x 'x)` or `(subtypep 'x t)`. The standard leaves this undefined, since the arguments must be type specifiers; Coalton's match compiler depends on it. TYPEP still signals an error for an undefined type.

## Implementation choices

The standard leaves these behaviors to the implementation, or implementations differ on them. Miser makes the following choices.

- **An optimize proclamation in a file ends with the file.** COMPILE-FILE and LOAD restore the optimize policy when they return, as they restore `*package*` and `*readtable*`. A top-level `(declaim (optimize ...))` applies to the rest of its file, both when COMPILE-FILE compiles the file and when LOAD loads its tape or source. A library that proclaims `(optimize (debug 3))` therefore does not change how later files compile. CLHS leaves unspecified whether the compile-time side effects of DECLAIM persist after the file has been compiled. PROCLAIM establishes a declaration in the global environment. Restoring the policy after LOAD departs from a literal reading of that text, and SBCL makes the same choice. The other proclamations of a file, such as SPECIAL, INLINE, NOTINLINE and FTYPE, stay in effect after COMPILE-FILE and LOAD return. Outside a file, as at the REPL or with `-e`, PROCLAIM and DECLAIM change the global policy.

## Known issues

All 50 failures, grouped by cause. Where the test asks for more than the standard requires, the item says so.

**Evaluation and macros**
- PSETQ and MULTIPLE-VALUE-SETQ on symbol macros evaluate the place's subforms after the value forms instead of in left-to-right order (PSETQ.7, MULTIPLE-VALUE-SETQ.5, .8).
- `(values-list '(a b c . d))` signals a TYPE-ERROR whose datum, the whole list, satisfies its own expected type LIST (VALUES-LIST.ERROR.4).
- A free SPECIAL declaration in DOLIST's body does not reach its result form (DOLIST.17).
- The same holds for WITH-OUTPUT-TO-STRING's `:element-type` form (WITH-OUTPUT-TO-STRING.16).

**LOOP**
- In `when x collect it and collect it`, the second IT refers to the loop's test value instead of a user variable named IT (LOOP.14.29).
- After an arithmetic FOR clause such as `for x from 1 to 5` ends, FINALLY sees the stepped value 6 rather than 5, and an `of-type (integer 1 5)` declaration is violated on that last step (LOOP.1.39–43). The tests carry an upstream note.

**CLOS and compilation**
- When COMPILE-FILE dumps objects that use MAKE-LOAD-FORM, it does not run their creation and initialization forms in the order the dependencies require (MAKE-LOAD-FORM.ORDER.8, .13, .14).
- The MAX method combination returns a float-contagion result that the test does not expect. CLHS permits that result (DEFGENERIC-METHOD-COMBINATION.MAX.5).
- `*compile-file-truename*` and related names are not absolute when the file is named by a relative pathname (COMPILE-FILE.16).
- `(load stream :verbose t)` prints its message differently from what the test expects (LOAD.8).

**Types**
- UPGRADED-ARRAY-ELEMENT-TYPE is not monotonic over the suite's list of types (UPGRADED-ARRAY-ELEMENT-TYPE.8).
- SUBTYPEP of bounded complex types gives a wrong answer (SUBTYPEP-COMPLEX.8).
- TYPE-OF of a positive bignum returns a type that is not a subtype of UNSIGNED-BYTE, although the bignum is one (TYPE-OF.1).
- The built-in stream classes are STRUCTURE-CLASS metaobjects in CLOS, but the type system no longer places STREAM under STRUCTURE-OBJECT. The two views need to agree (ALL-STRUCTURE-CLASSES-ARE-SUBTYPES-OF-STRUCTURE-OBJECT, .2).
- STRINGP and `(typep x 'string)` disagree on an empty `(vector nil)`; the deviation above should hold for both (STRINGP.1).

**Sequences, arrays and streams with union result types**
- MAKE-SEQUENCE, MAP, CONCATENATE and COERCE accept a result type like `(or (vector bit) (vector t))` and pick one representation; the tests expect an error (MAKE-SEQUENCE.ERROR.15, MAP.ERROR.10, CONCATENATE.ERROR.6, COERCE.ERROR.10).
- This group needs a policy decision more than a fix.

**Streams**
- READ-BYTE, WRITE-BYTE, CLEAR-INPUT, CLEAR-OUTPUT, FINISH-OUTPUT and FORCE-OUTPUT given a non-stream signal a "no applicable method" SIMPLE-ERROR instead of a TYPE-ERROR. The Gray-stream dispatch is reached before the type check (READ-BYTE.ERROR.5, WRITE-BYTE.ERROR.4, CLEAR-INPUT.ERROR.5, CLEAR-OUTPUT.ERROR.3, FINISH-OUTPUT.ERROR.3, FORCE-OUTPUT.ERROR.3).
- PEEK-CHAR with a peek type of T skips a fixed set of whitespace characters instead of following the current readtable (PEEK-CHAR.20, .21).
- FRESH-LINE on an empty broadcast stream returns T instead of NIL (MAKE-BROADCAST-STREAM.4).
- LISTEN on a concatenated stream whose first component is exhausted returns NIL instead of looking at the next one (MAKE-CONCATENATED-STREAM.30).

**Pathnames**
- Two pathnames in the suite print readably as `#P""` but read back as unequal pathnames (PATHNAMES-PRINT-AND-READ-PROPERLY).

**Numbers: where the test is stricter than the standard**
- EXP and EXPT return zero on underflow instead of signaling FLOATING-POINT-UNDERFLOW (EXP.ERROR.8–11, EXPT.ERROR.8–11). CLHS leaves this to the implementation, and the tests carry an upstream note.
- MAX and MIN apply float contagion to a mixed fixnum and float result. CLHS explicitly permits this (MAX.2, MIN.2).
- VECTOR-PUSH-EXTEND grows a displaced vector to 10 elements where the test expects exactly 9. The extension is a minimum, so 10 is legal (VECTOR-PUSH-EXTEND.24).
