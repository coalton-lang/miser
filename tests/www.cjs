// Run after make wasm-web, with Playwright and its Chromium browser installed.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const http = require('node:http');
const {once} = require('node:events');
const {chromium} = require('playwright');

const root = 'build/www';
const boot = ['jffi.tape', 'miser-gray.tape', 'miser.mir'];
const assets = [...boot, 'jffi-dom.tape'];
const requests = [];
let program;

// Serve from a subdirectory; no help from a root-relative /miser URL.
const server = http.createServer((req, res) => {
    function send(type, body) {
        res.writeHead(200, {'Content-Type': type, 'Cache-Control': 'no-store'});
        res.end(body);
    }
    const path = req.url.slice('/app/'.length);
    if (!req.url.startsWith('/app/')) return res.writeHead(404).end();
    if (path === 'index.html') return send('text/html', fs.readFileSync(`${root}/index.html`));
    if (path === '') return send('text/html', `<!doctype html>
        <script>var Module = {print: console.log, printErr: console.error}</script>
        <script src="js/miser.js"></script>
        <script type="text/common-lisp">(defparameter *order* 1)</script>
        <script type="text/common-lisp" src="lisp/main.lisp">(error "src wins")</script>
        <script type="text/common-lisp">(assert (= *order* 2)) (format t "~&PASS~%")</script>`);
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
    const page = await browser.newPage();
    const url = `http://127.0.0.1:${server.address().port}/app/`;
    page.on('dialog', dialog => dialog.dismiss());
    page.on('pageerror', error => console.error(error));
    page.on('console', msg => { if (msg.type() === 'error') console.error(msg.text()); });
    async function run(code, expected) {
        requests.length = 0;
        program = code;
        await Promise.all([
            page.waitForEvent('console', {predicate: m => m.text() === 'PASS', timeout: 15000}),
            page.goto(url)
        ]);
        assert.deepEqual(requests.sort(), expected);
    }

    await run(`
        (ensure-directories-exist "OPFS:DATA;TEST.TXT")
        (with-open-file (s "OPFS:DATA;TEST.TXT" :direction :output) (write-line "hello" s))
        (with-open-file (s "OPFS:DATA;TEST.TXT" :direction :output :if-exists :supersede)
          (write-line "updated" s))`, boot);
    // A scalar write through a property path needs no intermediate JS handle.
    await run(`
        (let* ((obj (j:eval "({innerNode:{}})"))
               (next #j:Module:miserJffi:next))
          (setf (j:oget obj :inner-node :scroll-top) 42)
          (assert (= next #j:Module:miserJffi:next))
          (assert (= 42 (j:oget obj :inner-node :scroll-top))))`, []);
    // Time slicing is opt-in. A long callback should give the browser a
    // turn without letting a second callback enter the suspended VM.
    await run(`
        (setf #j:countUp (j:lambda (limit)
                           (let ((n 0)) (dotimes (i limit n) (incf n)))))`, []);
    assert.deepEqual(await page.evaluate(async () => {
        Module.miserTimeSlice = 1;
        const count = countUp(2000000);
        const queued = countUp(10);
        const suspended = count instanceof Promise && queued instanceof Promise;
        return [suspended, await count, await queued, countUp(5)];
    }), [true, 2000000, 10, 5]);
    // JS can still hold a released callback. Its fast-path arguments already
    // have bridge handles when Lisp detects the release; GC must drop them.
    await run(`
        (let ((cb (j:lambda (&rest args) (length args))))
          (setf #j:releasedCallback cb)
          (j:release cb))
        (setf #j:collectLisp (j:lambda () (miser-ext:gc :full t)))`, []);
    assert.deepEqual(await page.evaluate(() => {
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
    await run(`
        (setf #j:readLabel (j:lambda (obj key suffix)
                            (with-open-file (s "OPFS:DATA;TEST.TXT")
                              (assert (equal "updated" (read-line s))))
                            (concatenate 'string
                                         (j:call (j:callback #'identity) (j:oget obj key))
                                         suffix)))`, []);
    assert.deepEqual(await page.evaluate(async () => {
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
    await run(`
        (push #p"/opfs/" miser-ext:*module-directories*)
        (defvar *ready* nil)
        (setf #j:requireParent (j:lambda (*ready*) (require :parent)))`, []);
    await assert.rejects(page.evaluate(() => requireParent(false)), /child failed/);
    assert.equal(await page.evaluate(() => requireParent(true)), true);
    assert.equal(await page.evaluate(() => requireParent(false)), false);
    // Like the browser REPL, enter Lisp from JS after startup, not via J:CALL.
    // Start another async callback from a microtask queued during rewind.
    await run(`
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
                         (j:call (j:lambda (n) (+ n 1)) x)))`, []);
    assert.deepEqual(await page.evaluate(async () => {
        const first = loadDom(41);
        const queued = loadDom(42);
        return [await first, await queued, loadDom(43)];
    }), [42, 43, 44]);
    assert.match(await page.evaluate(() => saved), /after save/);
    assert.deepEqual(requests, ['jffi-dom.tape']);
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
        (load "MISER:JFFI-DOM.TAPE") (assert (miser-ext:package-locked-p :dom))`, []);
    // Damage a cached entry. Only that asset should be fetched again.
    await page.evaluate(async () => {
        const root = await navigator.storage.getDirectory();
        const cache = await (await root.getDirectoryHandle('miser')).getDirectoryHandle('cache');
        const file = await cache.getFileHandle(miserAssets['jffi.tape']);
        const writer = await file.createWritable();
        await writer.close();
    });
    await run('(assert (not (probe-file "OPFS:DATA;OTHER.TXT")))', ['jffi.tape']);
    requests.length = 0;
    const result = await page.evaluate(() => new Promise((resolve, reject) => {
        const worker = new Worker('worker.js');
        worker.onerror = event => reject(new Error(event.message));
        worker.onmessage = event => { worker.terminate(); resolve(event.data); };
        setTimeout(() => reject(new Error('Worker timed out')), 15000);
    }));
    assert.equal(result, 'PASS');
    assert.deepEqual(requests, []);
    await Promise.all([
        page.waitForEvent('console', {predicate: m => m.text().trim() === '"Hello World"', timeout: 15000}),
        page.goto(url + 'index.html')
    ]);
    await page.addInitScript(() => Object.defineProperty(navigator, 'storage', {value: undefined}));
    await run('(assert (not (ignore-errors (open "OPFS:LOST.TXT" :direction :output))))', boot);
}

(async () => {
    assert.deepEqual(fs.readdirSync(`${root}/js`).sort(), ['miser.js', 'miser.wasm']);
    assert.deepEqual(fs.readdirSync(`${root}/miser`).sort(), [...assets].sort());
    assert.ok(fs.statSync(`${root}/index.html`).isFile());
    const browser = await chromium.launch();
    try {
        server.listen(0, '127.0.0.1');
        await once(server, 'listening');
        await test(browser);
        console.log('PASS www');
    } finally {
        await browser.close();
        server.close();
    }
})().catch(error => { console.error(error); process.exitCode = 1; });
