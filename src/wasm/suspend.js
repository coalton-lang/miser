// Suspend one browser entry at a time, across both I/O and cooperative yields.
// Asyncify can rewind the outer Wasm export, not intervening JavaScript calls.
function miserSuspend(wake, work, fail) {
    const state = Module['miserJffi'];
    const frame = state?.frame;
    if (frame) {
        if (Asyncify.exportCallStack.length !== 1)
            return wake(fail(new Error('Asynchronous file access in a reentrant JFFI callback')));
        // A dispatch may suspend many times before returning its final result.
        if (!frame.done) frame.done = Asyncify.whenDone();
        wake = state.withFrame.bind(state, frame, wake);
    }
    Module['miserWait'] = work().then(() => {
        Module['miserWait'] = null;
        wake(0);
    }, error => {
        Module['miserWait'] = null;
        wake(fail(error));
    });
}

// Only opt-in, outermost browser callbacks may yield. A nested callback
// must finish before its JavaScript caller can return to Lisp.
function miserYield() {
    if (Asyncify.state === Asyncify.State.Rewinding) return Asyncify.handleSleep();
    const slice = Module['miserTimeSlice'];
    if (!(slice > 0) || Asyncify.exportCallStack.length !== 1) return;
    const frame = Module['miserJffi']?.frame;
    if (!frame) return;
    const now = performance.now();
    if (!frame.deadline) frame.deadline = now + slice;
    if (now < frame.deadline) return;
    frame.deadline = 0;
    // A normal-priority task gives timers and rendering a turn too.
    const nextTask = () => globalThis.scheduler?.postTask
        ? scheduler.postTask(() => {}) : new Promise(resolve => setTimeout(resolve, 0));
    Asyncify.handleSleep(wake => miserSuspend(wake, nextTask, () => 0));
}
