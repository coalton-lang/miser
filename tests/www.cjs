// After make wasm-web: node tests/www.cjs [chrome|safari]
const assert = require('node:assert/strict');
const fs = require('node:fs');
const http = require('node:http');
const {once} = require('node:events');
const {execFileSync} = require('node:child_process');
const target = process.argv[2] || 'chrome';
assert.ok(['chrome', 'safari'].includes(target), 'Usage: node tests/www.cjs [chrome|safari]');
const safari = target === 'safari';

const root = 'build/www';
const boot = ['jffi.tape', 'miser-gray.tape', 'miser.mir'];
const assets = [...boot, 'jffi-dom.tape'];
const requests = [];
let program, report, next, check, noStorage;

// Run the same page scripts in Chrome and in real Safari, without requiring
// Remote Automation. Report one result per navigation; Node's assertions
// decide whether to continue to the next page.
function client(marker, check) {
    const log = console.log;
    const errors = [];
    let sent = false;
    async function send(result) {
        if (sent) return;
        sent = true;
        const response = await fetch('report', {
            method: 'POST', body: JSON.stringify({...result, ua: navigator.userAgent})
        });
        const url = await response.text();
        if (url) location.replace(url);
        else document.body.textContent = 'Miser browser tests finished. See the terminal for results.';
    }
    addEventListener('error', e => send({error: e.message}));
    addEventListener('unhandledrejection', e => send({error: String(e.reason)}));
    window.prompt = () => null;
    console.error = (...args) => errors.push(args.join(' '));
    console.log = message => {
        log(message);
        if (String(message).trim() === marker) {
            // Leave the Wasm startup entry before making browser callbacks.
            setTimeout(async () => {
                try { await send({value: await check()}); }
                catch (e) { await send({error: String(e) + '\n' + e.stack}); }
            }, 0);
        }
    };
    setTimeout(() => send({error: 'Timed out: ' + errors.join('\n')}), 15000);
}

// Serve from a subdirectory; no help from a root-relative /miser URL.
const server = http.createServer((req, res) => {
    function send(type, body) {
        res.writeHead(200, {'Content-Type': type, 'Cache-Control': 'no-store'});
        res.end(body);
    }
    const path = req.url.slice('/app/'.length);
    if (!req.url.startsWith('/app/')) return res.writeHead(404).end();
    if (path === 'report' && req.method === 'POST') {
        req.setEncoding('utf8');
        let body = '';
        req.on('data', data => { body += data; });
        req.on('end', () => {
            let result;
            try { result = JSON.parse(body); }
            catch { return res.writeHead(400).end(); }
            next = url => { next = null; send('text/plain', url); };
            report(result);
        });
        return;
    }
    if (path === '' || path === 'index.html') {
        const marker = path ? '"Hello World"' : 'PASS';
        const setup = `<meta charset="utf-8"><script>
            ${noStorage ? "Object.defineProperty(navigator, 'storage', {value: undefined})" : ''};
            (${client})(${JSON.stringify(marker)}, ${check});
        </script>`;
        if (path) return send('text/html', fs.readFileSync(`${root}/index.html`, 'utf8')
            .replace('<!doctype html>', '<!doctype html>' + setup));
        return send('text/html', `<!doctype html>${setup}
        <script>var Module = {print: console.log, printErr: console.error}</script>
        <script src="js/miser.js"></script>
        <script type="text/common-lisp">(defparameter *order* 1)</script>
        <script type="text/common-lisp" src="lisp/main.lisp">(error "src wins")</script>
        <script type="text/common-lisp">(assert (= *order* 2)) (format t "~&PASS~%")</script>`);
    }
    if (path === 'lisp/main.lisp') return send('text/common-lisp', `
        (assert (= *order* 1)) (incf *order*)
        (assert (member :wasm32 *features*))
        (assert (not (member :jffi *features*)))
        (assert (miser-ext:package-locked-p :jffi)) (assert (not (find-package :dom)))
        (assert (probe-file "MISER:MISER.MIR"))
        (assert (not (probe-file "MISER:MISER-SOCKET.TAPE")))
        ${program}`);
    if (path === 'worker.js') return send('text/javascript', `
        self.Module = {
            locateFile: name => '/app/js/' + name,
            arguments: ['--control-stack-size', '16', '/miser/miser.mir',
                        '-e', '(assert (find-package :jffi))', '-e', '(format t "PASS~%")'],
            print: message => postMessage(message), printErr: message => postMessage('ERROR ' + message)
        };
        importScripts('js/miser.js');`);
    if (path === 'js/miser.js' || path === 'js/miser.wasm')
        return send(path.endsWith('.js') ? 'text/javascript' : 'application/wasm', fs.readFileSync(`${root}/${path}`));
    if (path.startsWith('miser/') && assets.includes(path.slice(6))) {
        requests.push(path.slice(6));
        return send('application/octet-stream', fs.readFileSync(`${root}/${path}`));
    }
    res.writeHead(404).end();
});

async function test(browser) {
    const url = `http://127.0.0.1:${server.address().port}/app/`;
    const page = browser && await browser.newPage();
    async function run(code, expected, fn = () => {}, path = '') {
        requests.length = 0;
        program = code;
        check = fn;
        const response = new Promise((resolve, reject) => {
            const timeout = setTimeout(() => reject(Error('No browser report for ' + code)), 25000);
            report = result => { clearTimeout(timeout); resolve(result); };
        });
        if (next) next(url + path);
        else if (safari) {
            // Background Safari tabs throttle timers used by the time-slice test.
            execFileSync('open', ['-a', 'Safari', url]);
        } else await page.goto(url);
        const {ua, error, value} = await response;
        if (safari) assert.match(ua, /Version\/.*Safari\//);
        if (expected === boot && !noStorage) console.log(ua);
        if (error) throw Error(error + '\n' + code);
        assert.deepEqual(requests.sort(), expected);
        return value;
    }

    await run(`
        (ensure-directories-exist "OPFS:DATA;TEST.TXT")
        (with-open-file (s "OPFS:DATA;TEST.TXT" :direction :output) (write-line "hello" s))
        (with-open-file (s "OPFS:DATA;TEST.TXT" :direction :output :if-exists :supersede)
          (write-line "updated" s))`, boot);
    // Start with only the OPFS index. Metadata should not read file contents,
    // and a writable open without a write must not publish a new version.
    assert.deepEqual(await run(`
        (setf #j:metadata (j:lambda ()
                            (assert (directory "OPFS:DATA;*.TXT"))
                            (assert (probe-file "OPFS:DATA;TEST.TXT"))
                            (file-write-date "OPFS:DATA;TEST.TXT")))
        (setf #j:cleanClose (j:lambda ()
                              (with-open-file (s "OPFS:DATA;TEST.TXT" :direction :io :if-exists :overwrite)
                                (assert (equal "updated" (read-line s))))))`, [], async () => {
        const file = File.prototype.arrayBuffer;
        const writable = FileSystemFileHandle.prototype.createWritable;
        let reads = 0, writes = 0;
        File.prototype.arrayBuffer = function () { reads++; return file.call(this); };
        FileSystemFileHandle.prototype.createWritable = function (...args) {
            writes++;
            return writable.apply(this, args);
        };
        const root = await navigator.storage.getDirectory();
        const home = await (await root.getDirectoryHandle('miser')).getDirectoryHandle('home');
        const dir = await home.getDirectoryHandle('data');
        const original = await (await dir.getFileHandle('test.txt')).getFile();
        const date = await metadata();
        const stat = Module.FS.stat('/opfs/data/test.txt');
        const before = reads;
        await cleanClose();
        return [stat.size, Math.floor(original.lastModified / 1000) + 2208988800 === date,
                before, reads, writes];
    }), [8, true, 0, 1, 0]);
    await run(`
        (with-open-file (s "OPFS:EMPTY.TXT" :direction :output))
        (with-open-file (s "OPFS:TRUNC.TXT" :direction :output) (write-string "remove me" s))
        (with-open-file (s "OPFS:SEEK.TXT" :direction :output) (write-string "abc" s))
        (with-open-file (s "OPFS:MOVE.TXT" :direction :output) (write-string "move" s))
        (ensure-directories-exist "OPFS:BEFORE;LAZY.TXT")
        (with-open-file (s "OPFS:BEFORE;LAZY.TXT" :direction :output) (write-string "lazy" s))`, []);
    await run(`
        (let ((miser-internal/pathnames/files:*supersede-in-place* t))
          (with-open-file (s "OPFS:TRUNC.TXT" :direction :output :if-exists :supersede)))
        (with-open-file (s "OPFS:SEEK.TXT" :direction :output :if-exists :append)
          (write-char #\\d s) (file-position s 1) (write-char #\\X s))
        (rename-file "OPFS:BEFORE" "OPFS:AFTER")
        (with-open-file (s "OPFS:AFTER;LAZY.TXT") (assert (equal "lazy" (read-line s))))
        (rename-file "OPFS:MOVE.TXT" "OPFS:DATA;RENAMED.TXT")
        (with-open-file (s "OPFS:DATA;RENAMED.TXT" :direction :output :if-exists :append)
          (write-char #\\d s))`, []);
    await run(`
        (dolist (path '("OPFS:EMPTY.TXT" "OPFS:TRUNC.TXT"))
          (with-open-file (s path) (assert (zerop (file-length s)))))
        (assert (not (probe-file "OPFS:BEFORE;LAZY.TXT")))
        (with-open-file (s "OPFS:AFTER;LAZY.TXT") (assert (equal "lazy" (read-line s))))
        (assert (not (probe-file "OPFS:MOVE.TXT")))
        (with-open-file (s "OPFS:DATA;RENAMED.TXT") (assert (equal "moved" (read-line s))))
        (with-open-file (s "OPFS:SEEK.TXT") (assert (equal "aXcd" (read-line s))))
        (j:eval "FileSystemFileHandle.prototype.move = undefined")
        (rename-file "OPFS:SEEK.TXT" "OPFS:FALLBACK.TXT")
        (let ((s (open "OPFS:FALLBACK.TXT" :direction :output :if-exists :supersede)))
          (write-string "discard" s) (close s :abort t))`, []);
    // Fail publication after the staging file closed. The old file must
    // survive both in this VM and after a reload, with no leftover .new.
    await run(`
        (assert (not (probe-file "OPFS:SEEK.TXT")))
        (j:eval "FileSystemFileHandle.prototype.move = async () => {
                   throw new DOMException('test move failure', 'NotAllowedError'); }")
        (assert (handler-case
                    (with-open-file (s "OPFS:FALLBACK.TXT" :direction :output :if-exists :supersede)
                      (write-string "bad" s) nil)
                  (file-error () t)))
        (with-open-file (s "OPFS:FALLBACK.TXT") (assert (equal "aXcd" (read-line s))))`, []);
    await run(`
        (assert (not (probe-file "/opfs/fallback.txt.new")))
        (with-open-file (s "OPFS:FALLBACK.TXT") (assert (equal "aXcd" (read-line s))))
        (let ((old (open "OPFS:FALLBACK.TXT" :direction :output :if-exists :overwrite)))
          (with-open-file (s "OPFS:FALLBACK.TXT" :direction :output :if-exists :supersede)
            (write-string "replacement" s))
          (write-string "stale" old) (close old))`, []);
    await run(`
        (with-open-file (s "OPFS:FALLBACK.TXT") (assert (equal "replacement" (read-line s))))`, []);
    // A scalar write through a property path needs no intermediate JS handle.
    await run(`
        (let* ((obj (j:eval "({innerNode:{}})"))
               (next #j:Module:miserJffi:next))
          (setf (j:oget obj :inner-node :scroll-top) 42)
          (assert (= next #j:Module:miserJffi:next))
          (assert (= 42 (j:oget obj :inner-node :scroll-top))))`, []);
    // Time slicing is opt-in. A long callback should give the browser a
    // turn without letting a second callback enter the suspended VM.
    assert.deepEqual(await run(`
        (setf #j:countUp (j:lambda (limit)
                           (let ((n 0)) (dotimes (i limit n) (incf n)))))`, [], async () => {
        Module.miserTimeSlice = 1;
        const count = countUp(2000000);
        const queued = countUp(10);
        const suspended = count instanceof Promise && queued instanceof Promise;
        return [suspended, await count, await queued, countUp(5)];
    }), [true, 2000000, 10, 5]);
    // JS can still hold a released callback. Its fast-path arguments already
    // have bridge handles when Lisp detects the release; GC must drop them.
    assert.deepEqual(await run(`
        (let ((cb (j:lambda (&rest args) (length args))))
          (setf #j:releasedCallback cb)
          (j:release cb))
        (setf #j:collectLisp (j:lambda () (miser-ext:gc :full t)))`, [], () => {
        const args = [{}, {}, {}, {}];
        const errors = [];
        for (let n = 1; n <= args.length; n++) {
            try { releasedCallback(...args.slice(0, n)); }
            catch (e) { errors.push(e.message); }
        }
        collectLisp();
        const retained = [...Module.miserJffi.refs.values()].filter(v => args.includes(v));
        return [errors, retained.length];
    }), [Array(4).fill('Released Lisp callback.'), 0]);
    // Keep three arguments alive across suspend/rewind, including a nested
    // callback and a string result borrowed from the Lisp heap.
    assert.deepEqual(await run(`
        (setf #j:readLabel (j:lambda (obj key suffix)
                            (with-open-file (s "OPFS:DATA;TEST.TXT")
                              (assert (equal "updated" (read-line s))))
                            (concatenate 'string
                                         (j:call (j:callback #'identity) (j:oget obj key))
                                         suffix)))`, [], async () => {
        const first = readLabel({x: 'α'}, 'x', '1');
        const second = readLabel({y: 'β'}, 'y', '2');
        return [first instanceof Promise, await first, await second];
    }), [true, 'α1', 'β2']);
    // A failed nested REQUIRE must leave the parent retryable in the same VM.
    await run(`
        (with-open-file (s "OPFS:PARENT.LISP" :direction :output)
          (write-line "(require :child) (provide :parent)" s))
        (with-open-file (s "OPFS:CHILD.LISP" :direction :output)
          (print '(unless *ready* (error "child failed")) s)
          (print '(provide :child) s))`, []);
    assert.deepEqual(await run(`
        (push #p"/opfs/" miser-ext:*module-directories*)
        (defvar *ready* nil)
        (setf #j:requireParent (j:lambda (*ready*) (require :parent)))`, [], async () => {
        let failed = false;
        try { await requireParent(false); } catch (e) { failed = /child failed/.test(e.message); }
        return [failed, await requireParent(true), await requireParent(false)];
    }), [true, true, false]);
    // Like the browser REPL, enter Lisp from JS after startup, not via J:CALL.
    // Start another async callback from a microtask queued during rewind.
    assert.deepEqual(await run(`
        (setf #j:saveNote (j:lambda ()
                          (with-open-file (s "OPFS:DATA;NOTE.TXT" :direction :output)
                            (write-line "saved" s))
                          (error "after save")))
        (setf #j:loadDom (j:lambda (x)
                         (when (require "jffi-dom")
                           (with-open-file (s "OPFS:DATA;TEST.TXT")
                             (assert (equal (read-line s) "updated")))
                           (j:eval "queueMicrotask(() => {
                              globalThis.saved = saveNote().catch(e => e.message);
                            })"))
                         (assert (find-package :dom))
                         (j:call (j:lambda (n) (+ n 1)) x)))`, ['jffi-dom.tape'], async () => {
        const first = loadDom(41);
        const queued = loadDom(42);
        return [await first, await queued, loadDom(43), await saved];
    }), [42, 43, 44, 'after save']);
    await run(`
        (with-open-file (s "OPFS:DATA;NOTE.TXT") (assert (equal (read-line s) "saved")))
        (delete-file "OPFS:DATA;NOTE.TXT")
        (assert (directory "OPFS:DATA;*.TXT"))
        (with-open-file (s "OPFS:DATA;TEST.TXT") (assert (equal (read-line s) "updated")))
        (rename-file "OPFS:DATA;TEST.TXT" "OPFS:DATA;OTHER.TXT")
        (require "jffi-dom") (require "jffi-dom")
        (assert (dom:? "body"))`, []);
    await run(`
        (assert (not (probe-file "OPFS:DATA;TEST.TXT")))
        (delete-file "OPFS:DATA;OTHER.TXT")
        (let ((debug-io *debug-io*))
          (load "MISER:JFFI.TAPE")
          (assert (eq *debug-io* debug-io))
          (assert (miser-ext:package-locked-p :jffi)))
        (load "MISER:JFFI-DOM.TAPE") (assert (miser-ext:package-locked-p :dom))`, [], async () => {
        // Damage a cached entry. Only that asset should be fetched again.
        const root = await navigator.storage.getDirectory();
        const cache = await (await root.getDirectoryHandle('miser')).getDirectoryHandle('cache');
        const file = await cache.getFileHandle(miserAssets['jffi.tape']);
        const writer = await file.createWritable();
        await writer.close();
    });
    await run('(assert (not (probe-file "OPFS:DATA;OTHER.TXT")))', ['jffi.tape']);
    const result = await run('', [], () => new Promise((resolve, reject) => {
        const worker = new Worker('worker.js');
        worker.onerror = event => reject(new Error(event.message));
        worker.onmessage = event => { worker.terminate(); resolve(event.data); };
        setTimeout(() => reject(new Error('Worker timed out')), 15000);
    }));
    assert.equal(result, 'PASS');
    await run(fs.readFileSync('tests/jffi.lisp', 'utf8'), []);
    await run('', [], undefined, 'index.html');
    noStorage = true;
    await run('(assert (not (ignore-errors (open "OPFS:LOST.TXT" :direction :output))))', boot);
}

(async () => {
    assert.deepEqual(fs.readdirSync(`${root}/js`).sort(), ['miser.js', 'miser.wasm']);
    assert.deepEqual(fs.readdirSync(`${root}/miser`).sort(), [...assets].sort());
    assert.ok(fs.statSync(`${root}/index.html`).isFile());
    let browser;
    if (!safari) {
        const {chromium} = require('playwright');
        browser = await chromium.launch({executablePath: process.env.CHROME || chromium.executablePath()});
        console.log('Chrome', browser.version());
    }
    try {
        server.listen(0, '127.0.0.1');
        await once(server, 'listening');
        await test(browser);
        console.log('PASS www', safari ? 'Safari' : 'Chrome');
    } finally {
        if (next) next('');
        if (browser) await browser.close();
        server.close();
        server.closeAllConnections();
    }
})().catch(error => { console.error(error); process.exitCode = 1; });
