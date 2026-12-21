/* Browser only. Keep MEMFS hits synchronous. Asyncify can resume a browser
 * event's Wasm entry point, but not an intervening JavaScript call. */
#include <emscripten.h>

EM_JS(int, miser_web_file, (const char *operation, const char *path, const char *other, int fd), {
    return Asyncify.handleSleep(wake => {
        const fail = error => {
            console.error('Miser filesystem:', error);
            return -1;
        };
        let work;
        try {
            work = miserFiles.operation(UTF8ToString(operation),
                path && UTF8ToString(path), other && UTF8ToString(other), fd);
        } catch (error) {
            return wake(fail(error));
        }
        if (!work) return wake(0);
        miserSuspend(wake, work, fail);
    });
})
