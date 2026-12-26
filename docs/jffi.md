# JFFI: JavaScript FFI

JavaScript FFI for the Miser Wasm build.

## Packages
+ `JFFI` (nickname `J`)
  + `JFFI/CORE` — core JS interop
  + `JFFI/CONSOLE` — JS console as a `character-output-stream` via `miser-gray`
+ `JFFI/DOM` (nicknames `DOM`)
  + lazy DOM module, load with `(require "jffi-dom")`

## Usage
### Values
|Lisp value                                    |JavaScript value   |
|----------------------------------------------|-------------------|
|`nil`                                         |`false`            |
|`t`                                           |`true`             |
|`j:+null+`                                    |`null`             |
|`j:+undefined+`                               |`undefined`        |
|`(integer -9007199254740991 9007199254740991)`|Number             |
|integer outside safe range                    |error              |
|other numbers (floats)                        |Number             |
|string                                        |String, UTF-8      |
|keyword                                       |lower camel case (`:foo-bar` → `"fooBar"`)|
|other symbols                                 |symbol name (`'foo-bar` → `"FOO-BAR"`)|
|JFFI reference                                |referenced JS value|

```lisp
(j:oget #j:Math "missing") ; => j:+undefined+
(j:eval "null")            ; => j:+null+
(j:eval "1.5")             ; => 1.5d0
(j:eval "3.0")             ; => 3
(j:eval "-0.0")            ; => -0.0d0
(j:eval "9007199254740992") ; => 9007199254740992d0
```

Whenever a Lisp value crosses into JavaScript, a keyword becomes a camelCase
string. This applies to property and method names, arguments, object keys and
values, and callback results. Hyphens separate words; empty words are ignored
and acronyms are treated like other words (`:allow-proposed-api` → `"allowProposedApi"`).
Use a string for exact spelling, including `"innerHTML"` or `"FOO-BAR"`.
This does not change `#j:` paths or arguments passed to Lisp functions.

Unpaired UTF-16 surrogates in JS strings become U+FFFD on conversion to Lisp.

All other JS values (arrays, objects, functions, promises, DOM nodes, symbols,
BigInts) stay as opaque JFFI references.

### Reader macro `#j:`
```lisp
#j:document              ; globalThis.document
#j:document:title        ; document.title
#j:window:location:href  ; window.location.href
#j:arr:0                 ; arr[0]
#j:arr:0:name            ; arr[0].name
#j:arr:i                 ; arr.i (literal key "i", not a variable)
(setf #j:document:title "Hello World")
(setf #j:arr:0 42)
```

`#j:` is enabled when JFFI loads. A decimal segment is an index; for a computed
index use `j:oget` with a Lisp value, e.g. `(j:oget #j:arr i)`.

## Exported API
### JFFI
+ `(j:eval EXPRESSION)` **Function**

  ```lisp
  (j:eval "1 + 2 * 4") ; => 9
  (j:eval "document.title") ; => global document.title
  ```

+ `(j:oget OBJECT &rest PROPERTIES)` **Function** / `(setf (j:oget ...) VALUE)`

  ```lisp
  (j:oget event "type")              ; property
  (j:oget node :text-content)         ; node.textContent
  (setf (j:oget node :text-content) "Ready")
  (j:oget #j:arr 0)                  ; numeric index
  (j:oget #j:arr 0 "name")           ; chained properties
  (j:oget (j:oget obj "a") "b")      ; same as (j:oget obj "a" "b")
  (j:oget obj)                       ; no keys => obj
  (setf (j:oget obj "theme") "dark") ; write property
  (setf (j:oget obj "settings" "theme") "dark")
  (setf (j:oget obj :display-options :text-color) "red")
  ```

  A multi-key write evaluates the object, keys and new value once, in that
  order. It encodes all of them before any path getter runs, so a conversion
  error prevents traversal. JavaScript performs the write in one bridge
  operation, without a Lisp handle for the intermediate receiver. Literal
  keyword keys are converted at compile time. `setf` returns the original
  Lisp value, even when JavaScript receives a converted value.

  If a getter must run **before** evaluating the new value, use an explicit
  inner read: `(setf (j:oget (j:oget obj :settings) :theme) (next-theme))`.

  `#j:` is shorthand for property chains rooted at `globalThis`:

  ```lisp
  #j:document:title                  ; globalThis.document.title
  ```

+ `(j:call FUNCTION &rest ARGS)` **Function** / **Compiler Macro**

  ```lisp
  (j:call #j:Math:floor 3.4)              ; => 3, receiver is Math
  (j:call #j:console:log "Hello")         ; console.log("Hello")
  (j:call #j:document:querySelector "#app") ; receiver is document
  (j:call (j:oget node :get-attribute) :id) ; node.getAttribute("id")
  (j:call #j:String :foo-bar)              ; => "fooBar"

  (let ((arr #j:arr) (method "push") (value 4))
    (j:call (j:oget arr method) value))   ; dynamic method, receiver is arr

  ;; Extracted method value: no implicit receiver.
  (let ((q #j:document:querySelector))
    (j:call q "#app"))                    ; this is undefined

  ;; Lisp functions fall back to FUNCALL.
  (j:call #'+ 1 2)                        ; => 3
  (j:call #'identity :foo-bar)             ; => :FOO-BAR
  (j:call #'(lambda (x) (* x 2)) 3)       ; => 6
  (apply #'j:call #j:Math:max '(1 2 3))   ; => 3
  ```

  A direct method call such as `(j:call #j:foo:bar x y z)` proceeds in this order:

  1. Get `#j:foo` once and keep it as the receiver.
  2. Evaluate `x`, `y`, and `z` from left to right.
  3. Look up `bar` on that receiver and call it with the receiver as `this`.

  For `(j:call #j:foo:bar 1 2)` or `(j:call #j:foo:bar)`, the compiler can
  send the literal arguments and the entire path in one bridge operation.
  JavaScript resolves `foo` once, then looks up `bar` and calls it with
  `foo` as `this`. This shortcut requires literal string, keyword or safe
  integer keys and no arguments other than literal numbers in the supported
  range, strings, keywords or booleans. Literal keywords are converted at
  compile time. A variable argument still uses the order above.

  For `(j:call (j:oget obj key) x)`, the `key` expression is evaluated after
  `obj` and before `x`. The property lookup itself still happens after `x`.
  **Avoid getters with side effects.** Unlike `foo.bar(x)` in JavaScript,
  the method getter runs after argument evaluation. If it throws, argument
  side effects have already happened. If an argument replaces `foo.bar`,
  the call uses the replacement on the original receiver.

  Use `(j:oget obj "a" "b")` for a single traversal. Nested literal string,
  keyword and integer keys may be combined; dynamic keys retain their evaluation order.

+ `(j:new CONSTRUCTOR &rest ARGS)` **Function**

  ```lisp
  (j:new #j:Date 2026 12 19) ; new Date(2026, 12, 19)
  (j:new #j:Array 1 2 3)     ; new Array(1, 2, 3)
  (j:new #j:Object)          ; new Object()
  ```

+ `(j:make-object [KEY VALUE]*)` **Function** / **Compiler Macro**
+ `(j:plist-to-object PLIST)` **Function**
+ `(j:alist-to-object ALIST)` **Function**

  Create a fresh plain JavaScript object in one bridge operation. `make-object`
  takes alternating keys and values. For an existing list, use `plist-to-object`
  for alternating keys and values or `alist-to-object` for `(key . value)`
  conses. Both pack the list directly without modifying it.

  ```lisp
  (j:make-object)                              ; {}
  (j:make-object :cols 80 :cursor-blink t)      ; {cols: 80, cursorBlink: true}
  (j:plist-to-object '(:cols 80 :rows 24))
  (j:alist-to-object '((:cols . 80) (:rows . 24)))
  (j:make-object "theme" (j:make-object "background" "black"))
  ```

  Keys and values follow the [usual conversions](#values): for example,
  `:cols` becomes `"cols"`. Lists are not converted recursively.
  Each key defines an own, writable, enumerable, configurable data property,
  even `"__proto__"`. The last value for a repeated key wins. An unmatched
  key signals `j:js-error`. Use `j:new` instead to invoke a constructor.

+ `(j:typeof OBJECT)` **Function**

  ```lisp
  (j:typeof #j:Math)         ; => "object"
  (j:typeof #j:Math:floor)   ; => "function"
  (j:typeof "lisp string")   ; => (type-of "lisp string")
  (j:typeof 42)              ; => (type-of 42)
  ```

+ `(j:instanceof OBJECT CONSTRUCTOR)` **Function**

  ```lisp
  (j:instanceof (j:new #j:Date) #j:Date) ; => t
  ```

+ `(j:in KEY OBJECT)` **Function**

  ```lisp
  (j:in "floor" #j:Math)   ; => t
  (j:in "missing" #j:Math) ; => nil
  ```

+ `(j:js-eq A B)` **Function**

  ```lisp
  (j:js-eq #j:Math (j:oget #j:globalThis "Math")) ; => t, JS ===
  (j:js-eq j:+null+ j:+undefined+)                ; => nil
  ```

+ `(j:callback FUNCTION)` **Function**

  The bridge passes up to three arguments directly to the dispatcher and
  returns the result in the same invocation. Larger calls fetch arguments
  from the current JS frame. Both paths use the actual argument count, not
  the declared lambda list. Rebuild and deploy the Wasm runtime and JFFI
  tapes together; the callback protocol is internal.

  ```lisp
  (let ((cb (j:callback (lambda (event) (print event)))))
    (j:call #j:document:addEventListener "click" cb)
    ;; keep CB to remove the same listener later
    (j:call #j:document:removeEventListener "click" cb)
    (j:release cb))
  ```

+ `(j:lambda LAMBDA-LIST &body BODY)` **Macro**

  ```lisp
  (j:lambda (event) (print event))
  ;; expands to
  (j:callback (lambda (event) (print event)))

  (j:call #j:setTimeout (j:lambda () (print :tick)) 100)
  (setf #j:document:onclick (j:lambda (e) (print e)))
  ```

+ `(j:release REFERENCE)` **Function**

  ```lisp
  (let ((obj (j:new #j:Object)))
    (j:release obj) ; drop JS handle now; idempotent
    (j:release obj))
  ;; Without release, unreachable references are finalized by GC.
  ```

+ `j:js-error` **Condition**

  ```lisp
  (handler-case
      (j:eval "throw new Error('bad input')")
    (j:js-error (condition)
      (format t "~A" condition))) ; => JavaScript: Error: bad input
  ```

+ `j:+null+` **Variable**

  ```lisp
  (j:js-eq j:+null+ (j:eval "null")) ; => t
  (j:oget j:+null+ "prop")           ; signals j:js-error
  ```

+ `j:+undefined+` **Variable**

  ```lisp
  (j:js-eq j:+undefined+ (j:oget #j:Math "missing")) ; => t
  ```

### JFFI/CONSOLE
+ `j:console-stream` **Class** — character output stream backed by `console.log`

  ```lisp
  (let ((s (make-instance 'j:console-stream)))
    (write-string "hello " s)
    (write-char #\newline s)          ; console.log("hello ")
    (write-string "buffered" s)
    (finish-output s)                 ; console.log("buffered")
    (write-string "dropped" s)
    (clear-output s))                 ; discard "dropped"
  ```

+ `j:*console*` **Variable** — default `j:console-stream`

  ```lisp
  (format j:*console* "Hello ~A~%" "world") ; console.log("Hello world")
  (write-string "same line" j:*console*)
  (finish-output j:*console*)
  ```

  In the Wasm build, the output side of `*debug-io*` is `j:*console*`.

### JFFI/DOM
```lisp
(require "jffi-dom") ; defines JFFI/DOM with nickname DOM
```

+ `dom:dom` **Class**

  ```lisp
  (typep (dom:? "#app") 'dom:dom) ; => t
  ```

+ `(dom:create-element TAG &key parent id class text src)` **Function**

  ```lisp
  (dom:create-element "p" :parent parent :id "msg" :class "item" :text "Hello")
  ;; creates <p>, sets id/class/text/src, appends to parent
  ```

+ `(dom:create-div &rest keys)` **Function**
+ `(dom:create-img &rest keys)` **Function**
+ `(dom:create-button &rest keys)` **Function**
+ `(dom:create-span &rest keys)` **Function**

```lisp
(dom:create-div :parent root :id "node" :class "item")
(dom:create-button :parent node :text "Click")
(dom:create-span :parent node)
```

+ `(dom:query-select QUERY &optional ROOT)` **Function** — alias `dom:?`

  ```lisp
  (dom:query-select "#app")        ; root defaults to document
  (dom:? ".item" node)             ; search inside node
  (dom:? "#missing")               ; => nil
  ```

+ `(dom:query-select-all QUERY &optional ROOT)` **Function**

  ```lisp
  (j:oget (dom:query-select-all ".item") "length") ; native NodeList
  ```

+ `(dom:query-select-all! QUERY &optional ROOT)` **Function** — alias `dom:?!`

  ```lisp
  (length (dom:query-select-all! ".item")) ; => list of dom:dom
  (dom:?! ".item" node)                    ; list for node's matches
  ```

+ `(dom:parent NODE)` **Function**

  ```lisp
  (dom:parent img) ; parentElement as dom:dom or nil
  ```

+ `(dom:id NODE)` **Function** / `(setf (dom:id NODE) VALUE)`

  ```lisp
  (dom:id node)                       ; => "node"
  (setf (dom:id node) "renamed")
  ```

+ `(dom:inner-html NODE)` **Function** / `(setf (dom:inner-html NODE) VALUE)`

  ```lisp
  (dom:inner-html node)                    ; raw HTML content
  (setf (dom:inner-html node) "<p>Hi</p>")
  ```

+ `(dom:style NODE PROPERTY)` **Function** / `(setf (dom:style NODE PROPERTY) VALUE)`

  ```lisp
  (dom:style node "color")        ; CSS property value
  (setf (dom:style node "color") "red")
  ```

+ `(dom:width NODE &optional UNIT)` **Function** / **Setf** — also `height`, `left`, `top`

  Get or set an inline CSS length. With `UNIT` `nil`, the value is a CSS
  string. With a unit keyword, the getter returns a number and the setter
  accepts a number. Supported units are `:px`, `:em`, `:vh` and `:vw`.

  ```lisp
  (setf (dom:width node) "3px")       ; set with a CSS string
  (dom:width node)                     ; => "3px"
  (setf (dom:width node :px) 4)        ; set 4px
  (dom:width node :px)                 ; => 4
  (setf (dom:left node :em) 1.5)
  (dom:left node :em)                  ; => 1.5
  ```

  An unset numeric value returns `nil`. An unsupported unit or a value whose
  unit does not match signals an error.

+ `(dom:margin NODE &optional UNIT)` **Function** / **Setf**
  — also `padding`. The side accessors `margin-left`, `margin-right`,
  `margin-top`, `margin-bottom`, `padding-left`, `padding-right`,
  `padding-top` and `padding-bottom` use the same unit handling.

  ```lisp
  (setf (dom:margin node) "1em")
  (setf (dom:padding node :px) 8)
  (dom:padding node :px)               ; => 8
  (setf (dom:padding-left node :px) 4)
  (dom:padding-left node :px)          ; => 4
  (setf (dom:margin-top node :px) 2)
  ```

+ `(dom:visiblep NODE)` **Function** / `(setf (dom:visiblep NODE) VISIBLE)`
+ `(dom:show NODE)` **Function**
+ `(dom:hide NODE)` **Function**

  Visibility reflects the element's `hidden` property.

  ```lisp
  (dom:visiblep node)          ; => t
  (dom:hide node)              ; node.hidden = true
  (dom:show node)              ; node.hidden = false
  (setf (dom:visiblep node) nil)
  ```

## Build
With Emscripten and Node.js on `PATH`, run `make wasm-web` to build the
complete browser site. It depends on `release-world`, so the first command
below is optional:

```sh
make release-world  # native release world: build/miser.mir
make wasm-web       # browser site: build/www/
```

Serve `build/www/` as a unit: `index.html`, `js/miser.js`, `js/miser.wasm`,
and `miser/` containing `miser.mir`, `miser-gray.tape`, `jffi.tape`, and
`jffi-dom.tape`. The native VM prepares the browser world from the release
world. Its startup hook loads JFFI in the browser. On Wasm, `save-the-world`
is **undefined behavior**; do not call it. Save worlds on the native host
instead.

The ordinary `make wasm` builds the upstream Node VM without JFFI.
The optional wasm32 builds define `MISER_WASM_JFFI` and dispatch through the
existing FOREIGN-CALL primitive, so the VM layout and world ABI stay unchanged.
Only the browser build defines `MISER_WEB` for asynchronous I/O and yielding.

### Smoke tests

After `make wasm-web`, run the same browser tests in Chrome or Safari.
The Chrome runner uses Playwright's Chrome for Testing by default; set
`CHROME` to select a different Chrome executable. The Safari runner opens
a tab on macOS and does not require Remote Automation. Keep that tab in
front for the timer tests. For Node.js, build the optional JFFI VM and load
the test directly:

```sh
node tests/www.cjs chrome    # default; requires Playwright and its browser
node tests/www.cjs safari    # macOS, system Safari
make wasm-jffi
node build/miser-jffi.js --control-stack-size 16 build/miser.mir \
  -l tools/wasm-host.lisp -e '(require "jffi")' -l tests/jffi.lisp
```

### Cross-compiling
Use the native Miser VM from the same build as the Wasm runtime. Load
`tools/wasm-host.lisp` to add `build/modules/wasm/` to `require`'s search
path for this process only. For example, from the repository root:

```sh
make build/modules/wasm/jffi-dom.tape
./build/miser-vm build/miser.mir -l tools/wasm-host.lisp \
    tools/build-module.lisp build/app.tape app.lisp
```

Put the dependency before any forms that refer to its packages or use `#j:`:

```lisp
;; app.lisp
(eval-when (:compile-toplevel :load-toplevel :execute)
  (require "jffi-dom")) ; use "jffi" instead for JS without DOM

(defun show-title ()
  (j:call #j:console:log (j:oget (dom:? "title") "textContent")))
```

This loads the real macros and reader on the host, and makes the Wasm tape
load DOM before resolving its symbols. The host cannot execute JavaScript:
keep JS operations out of compile-time evaluation. Publish `app.tape` with
its module dependencies and load it in Wasm. The public packages `JFFI` and
`JFFI/DOM` are locked after loading.

### Browser REPL integration test

To test the REPL from `4b6f86e`, extract its `examples/wasm/repl` into a
clean checkout of this branch. Build the browser VM explicitly: the example's
original `site` target assumes `make wasm` produces a browser VM.

```sh
git archive 4b6f86e examples/wasm/repl | tar xf -
make wasm-web build/modules/miser-term.tape
make -C examples/wasm/repl assets check-ed
(cd examples/wasm/repl && node tools/check.cjs chrome)
```

### Serving in a browser
Serve `build/www/` over HTTPS or localhost. Use `application/wasm` for
`.wasm` and `text/common-lisp` for `.lisp` files. A page may mix external
and inline scripts; they run in document order. Explicit `Module.arguments`
or `Module.noInitialRun` disable automatic script execution.

```html
<script src="js/miser.js" defer></script>
<script type="text/common-lisp">(require "jffi-dom")</script>
<script type="text/common-lisp" src="lisp/main.lisp"></script>
```

The loader resolves `../miser/` relative to the Wasm URL, including under a
site prefix. In a worker, use `Module.locateFile` to point to `js/` if the
worker script is elsewhere. The default world is `/miser/miser.mir`.

- `MISER:` names read-only runtime assets. The web world adds `/miser/`
  to `miser-ext:*module-directories*`. `REQUIRE`, `LOAD` and `PROBE-FILE`
  materialize a published asset on first access. JFFI and Gray are required
  during startup; JFFI/DOM is not. Native-only modules, including sockets,
  are not part of the browser build.
- `OPFS:` names user files in the origin-private file system. For example,
  `OPFS:DATA;NOTE.TXT` maps to `/opfs/data/note.txt` at runtime and
  `miser/home/data/note.txt` in OPFS. Names are indexed at startup.
  `probe-file`, `directory` and `file-write-date` can fetch metadata without
  reading the file contents. Opening a file loads its contents on demand;
  truncation skips that read. Closing a changed output file publishes its
  full contents before returning, including newly created or truncated empty
  files. An unchanged writable open and close does not rewrite the file.
  For repeated appends, keep a stream open to avoid a rewrite per chunk.
  Separate tabs do not share a live view of open files.

```lisp
(ensure-directories-exist "OPFS:DATA;NOTE.TXT")
(with-open-file (s "OPFS:DATA;NOTE.TXT" :direction :output
                                      :if-exists :supersede)
  (write-line "Hello" s))
;; Also works after reloading the page on the same origin.
(with-open-file (s "OPFS:DATA;NOTE.TXT") (read-line s))
```

`miser/cache/` in OPFS holds world and tape bytes keyed by the SHA-256
hashes embedded in `miser.js`. A missing or corrupt entry is fetched again.
Publish the loader and its assets together. Clearing site data removes both
cache and user files. Without OPFS, runtime assets still load from the
network, but the user directory is read-only.

The browser build uses Asyncify to suspend synchronous Lisp file operations
while waiting for browser I/O. A browser event callback can load a module
with `(require "jffi-dom")` or access OPFS. If it suspends, the JavaScript
caller gets a Promise for the result. Events arriving while Lisp is suspended
are deferred and also return Promises. Otherwise callbacks return synchronously.

For long-running browser callbacks, set `Module.miserTimeSlice` to a positive
number of milliseconds before loading the runtime. This opts in to periodically
yielding to the browser at interpreter safepoints. A callback that yields
returns a Promise, even without file I/O. The default is off.

A callback invoked synchronously **from Lisp through JavaScript** (for example,
by `Array.map` inside `j:call`) cannot suspend. Load any modules or files it
needs before making the call.
