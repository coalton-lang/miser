// /miser is a read-only view of the published assets. /opfs is a separate
// MEMFS mount: ordinary Lisp streams keep their synchronous POSIX semantics.
const miserFiles = (() => {
    let cache, home, base;
    const pendingAssets = new Set(); // manifest entries indexed before first read
    const pending = new WeakMap(); // MEMFS node -> as yet unread OPFS file

    async function write(directory, name, bytes) {
        const handle = await directory.getFileHandle(name, {create: true});
        const writer = await handle.createWritable();
        try {
            await writer.write(bytes);
            await writer.close();
        } catch (error) {
            await writer.abort().catch(() => {});
            throw error;
        }
    }

    async function valid(bytes, hash) {
        if (!globalThis.crypto?.subtle) return !cache;
        const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', bytes));
        return Array.from(digest, n => n.toString(16).padStart(2, '0')).join('') === hash;
    }

    async function asset(name) {
        const hash = miserAssets[name];
        if (cache) {
            try {
                const handle = await cache.getFileHandle(hash);
                const bytes = await (await handle.getFile()).arrayBuffer();
                if (await valid(bytes, hash)) return bytes;
            } catch (error) {
                if (error.name !== 'NotFoundError') console.warn('Miser cache read:', error);
            }
        }
        const url = new URL(name, base);
        const response = await fetch(url);
        if (!response.ok) throw new Error(`${url}: HTTP ${response.status}`);
        const bytes = await response.arrayBuffer();
        if (!await valid(bytes, hash)) throw new Error(`${url}: wrong asset version`);
        // Quota exhaustion must not prevent use of a downloaded runtime.
        if (cache) await write(cache, hash, bytes).catch(e => console.warn('Miser cache write:', e));
        return bytes;
    }

    async function materialize(name) {
        const bytes = await asset(name);
        const path = '/miser/' + name;
        const nested = pendingAssets.has(name);
        const target = nested ? path : '/miser';
        FS.chmod(target, nested ? 0o644 : 0o755);
        try {
            FS.writeFile(path, new Uint8Array(bytes), {mode: 0o444});
            pendingAssets.delete(name);
        } finally {
            FS.chmod(target, nested ? 0o444 : 0o555);
        }
    }

    // Index names for DIRECTORY, but don't read file contents until STAT/OPEN.
    async function index(directory, parent) {
        for await (const [name, handle] of directory.entries()) {
            const path = parent + '/' + name;
            if (handle.kind === 'directory') {
                FS.mkdir(path);
                await index(handle, path);
            } else {
                pending.set(FS.create(path), handle);
            }
        }
    }

    async function init() {
        const wasm = new URL(locateFile('miser.wasm'), location.href);
        base = new URL('../miser/', wasm);
        FS.mkdir('/miser');
        // Publish source trees for DIRECTORY without downloading their contents.
        const dirs = new Set();
        for (const name of Object.keys(miserAssets)) {
            if (!name.includes('/')) continue;
            const parts = name.split('/');
            const file = parts.pop();
            let dir = '/miser';
            for (const part of parts) {
                dir += '/' + part;
                if (!dirs.has(dir)) FS.mkdir(dir);
                dirs.add(dir);
            }
            FS.create(dir + '/' + file, 0o444);
            pendingAssets.add(name);
        }
        for (const dir of dirs) FS.chmod(dir, 0o555);
        if (navigator.storage?.getDirectory) {
            try {
                const root = await navigator.storage.getDirectory();
                const dir = await root.getDirectoryHandle('miser', {create: true});
                cache = await dir.getDirectoryHandle('cache', {create: true});
                home = await dir.getDirectoryHandle('home', {create: true});
            } catch (error) {
                console.warn('Miser OPFS unavailable:', error);
            }
        }
        FS.mkdir('/opfs');
        FS.mount(MEMFS, {}, '/opfs');
        if (home) await index(home, '/opfs');
        else FS.chmod('/opfs', 0o555); // never silently accept non-persistent writes
        await materialize('miser.mir');
    }

    async function restore(path, node) {
        const handle = pending.get(node);
        if (handle) {
            const file = await handle.getFile();
            FS.writeFile(path, new Uint8Array(await file.arrayBuffer()));
            FS.utime(path, file.lastModified, file.lastModified);
            pending.delete(node);
        }
    }

    async function parent(path) {
        const parts = path.slice('/opfs/'.length).split('/');
        const name = parts.pop();
        let dir = home;
        for (const part of parts) dir = await dir.getDirectoryHandle(part);
        return [dir, name];
    }

    async function save(path) {
        const [dir, name] = await parent(path);
        const node = FS.lookupPath(path).node;
        if (FS.isDir(node.mode)) {
            await dir.getDirectoryHandle(name, {create: true});
            for (const child of FS.readdir(path)) {
                if (child !== '.' && child !== '..') await save(path + '/' + child);
            }
        } else {
            await restore(path, node);
            await write(dir, name, FS.readFile(path));
        }
    }

    // Return a thunk only for operations that actually need to suspend Wasm.
    function operation(op, path, other, fd) {
        if (op === 'close') {
            const stream = FS.getStream(fd);
            if (!stream?.isWrite) return;
            path = FS.getPath(stream.node);
            // A removed or replaced file can still have an open descriptor.
            if (path.startsWith('/opfs/') && FS.analyzePath(path).object !== stream.node) return;
        } else {
            path = PATH_FS.resolve(path);
        }
        if (op === 'read' && path.startsWith('/miser/')) {
            const name = path.slice('/miser/'.length);
            if (Object.hasOwn(miserAssets, name) && (pendingAssets.has(name) || !FS.analyzePath(path).exists))
                return () => materialize(name);
        }
        if (!home || !path.startsWith('/opfs/')) return;
        if (op === 'read') {
            const node = FS.analyzePath(path).object;
            if (pending.has(node)) return () => restore(path, node);
            return;
        }
        if (op === 'close' || op === 'mkdir') return () => save(path);
        return async () => {
            // MEMFS refuses cross-mount renames. Publish the destination
            // before removing the source, including Lisp's .new replacement.
            if (op === 'rename') {
                const target = PATH_FS.resolve(other);
                if (target === path) return;
                await save(target);
            }
            const [dir, name] = await parent(path);
            await dir.removeEntry(name, {recursive: true});
        };
    }

    return {init, operation};
})();
