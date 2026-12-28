// Keep user preRun hooks; neither main nor onRuntimeInitialized should see
// a partially initialized filesystem.
const miserHooks = Module['preRun'] || [];
Module['preRun'] = typeof miserHooks === 'function' ? [miserHooks] : miserHooks;
Module['preRun'].push(() => {
    addRunDependency('miser-files');
    miserFiles.init().then(() => removeRunDependency('miser-files'), abort);
});

// Supply the world to the unmodified VM unless the caller chose one.
const miserDefault = !Module['arguments']?.length && !Module['noInitialRun'];
const miserArgs = ['--control-stack-size', '16', '/miser/miser.mir'];
if (miserDefault) Module['arguments'] = miserArgs;
if (miserDefault && typeof document !== 'undefined') {
    Module['preRun'].push(() => {
        addRunDependency('miser-scripts');
        async function loadScripts() {
            const scripts = document.querySelectorAll('script[type="text/common-lisp"]');
            if (scripts.length) {
                for (const [index, script] of scripts.entries()) {
                    let text = script.textContent;
                    if (script.hasAttribute('src')) {
                        const response = await fetch(script.src);
                        if (!response.ok) throw new Error(`${script.src}: HTTP ${response.status}`);
                        text = await response.text();
                    }
                    const path = `/tmp/script-${index}.lisp`;
                    FS.writeFile(path, text);
                    miserArgs.push('-l', path);
                }
            }
            removeRunDependency('miser-scripts');
        }
        const start = () => loadScripts().catch(abort);
        if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', start, {once: true});
        } else start();
    });
}
