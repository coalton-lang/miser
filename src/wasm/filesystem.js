// /miser is a read-only view of the published assets. /opfs is a separate
// MEMFS mount: ordinary Lisp streams keep their synchronous POSIX semantics.
const miserFiles = (() => {
    let cache, home, base;
    const pendingAssets = new Set(); // manifest entries indexed before first read
    const files = new WeakMap(); // OPFS state belongs to the inode, not a path or fd

    async function write(handle, bytes) {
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
        if (cache) {
            try {
                await write(await cache.getFileHandle(hash, {create: true}), bytes);
            } catch (error) {
                console.warn('Miser cache write:', error);
            }
        }
        return bytes;
    }

    async function materialize(name) {
        const bytes = await asset(name);
        const path = '/miser/' + name;
        const nested = pendingAssets.has(name);
        const target = nested ? path : '/miser';
        FS.chmod(target, nested ? 0o644 : 0o755);
        try {
            FS.writeFile(path, new Uint8Array(bytes), {mode: 0o444, canOwn: true});
            pendingAssets.delete(name);
        } finally {
            FS.chmod(target, nested ? 0o444 : 0o555);
        }
    }

    // Track mutations on this mount, not in MEMFS's shared tables. Timestamps
    // can coincide, and a writable descriptor may just be a permissions probe.
    function mountHome() {
        const root = FS.mount(MEMFS, {}, '/opfs');
        const dirs = {...root.node_ops,
            mknod(parent, name, mode, dev) {
                const node = MEMFS.node_ops.mknod(parent, name, mode, dev);
                if (FS.isDir(mode)) node.node_ops = dirs;
                if (FS.isFile(mode)) {
                    node.node_ops = attrs;
                    node.stream_ops = streams;
                    files.set(node, {dirty: true}); // persist empty creations too
                }
                return node;
            },
            rename(node, dir, name) {
                const replaced = dir.contents[name];
                MEMFS.node_ops.rename(node, dir, name);
                // POSIX renames the mirror first. Keep the old inode until
                // publication so a failed replacement can restore open fds too.
                if (FS.isFile(node.mode)) files.get(node).replaced = replaced;
            }
        };
        const attrs = {...MEMFS.ops_table.file.node,
            getattr(node) {
                const attr = MEMFS.node_ops.getattr(node);
                const state = files.get(node);
                if (state.pending && state.size !== undefined) {
                    attr.size = state.size;
                    attr.blocks = Math.ceil(attr.size / attr.blksize);
                    attr.mtime = new Date(state.modified);
                }
                return attr;
            },
            setattr(node, attr) {
                MEMFS.node_ops.setattr(node, attr);
                if (attr.size !== undefined) {
                    const state = files.get(node);
                    state.pending = false;
                    state.dirty = true;
                }
            }
        };
        const streams = {...MEMFS.ops_table.file.stream,
            write(stream, ...args) {
                const n = MEMFS.stream_ops.write(stream, ...args);
                if (n) files.get(stream.node).dirty = true;
                return n;
            }
        };
        root.node_ops = dirs;
    }

    // Index names without fetching metadata or file contents.
    async function index(directory, parent) {
        for await (const [name, handle] of directory.entries()) {
            const path = parent + '/' + name;
            if (handle.kind === 'directory') {
                FS.mkdir(path);
                await index(handle, path);
            } else {
                files.set(FS.create(path), {handle, pending: true});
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
        mountHome();
        if (home) await index(home, '/opfs');
        else FS.chmod('/opfs', 0o555); // never silently accept non-persistent writes
        await materialize('miser.mir');
    }

    async function restore(path, state, metadataOnly) {
        const file = await state.handle.getFile();
        if (metadataOnly) {
            state.size = file.size;
            state.modified = file.lastModified;
        } else {
            FS.writeFile(path, new Uint8Array(await file.arrayBuffer()), {canOwn: true});
            FS.utime(path, file.lastModified, file.lastModified);
            state.pending = false;
            state.dirty = false;
        }
    }

    async function parent(path) {
        const parts = path.slice('/opfs/'.length).split('/');
        const name = parts.pop();
        let dir = home;
        for (const part of parts) dir = await dir.getDirectoryHandle(part);
        return [dir, name];
    }

    async function publish(node, handle) {
        const state = files.get(node);
        // Safari can write the entire backing buffer of a typed-array view.
        // Copy only if MEMFS has spare capacity. Unread files are already
        // Blobs and need not be materialized for a directory copy.
        let bytes = state.pending ? await state.handle.getFile() : MEMFS.getFileDataAsTypedArray(node);
        if (bytes.buffer && bytes.byteLength !== bytes.buffer.byteLength) bytes = bytes.slice();
        await write(handle, bytes);
        state.handle = handle;
        state.dirty = false;
    }

    async function save(path, node, state) {
        if (state.handle) {
            try {
                await publish(node, state.handle);
                return;
            } catch (error) {
                if (error.name !== 'NotFoundError') throw error;
            }
        }
        const [dir, name] = await parent(path);
        await publish(node, await dir.getFileHandle(name, {create: true}));
    }

    async function copy(node, dir, name) {
        if (FS.isDir(node.mode)) {
            const target = await dir.getDirectoryHandle(name, {create: true});
            for (const child of Object.keys(node.contents)) {
                await copy(node.contents[child], target, child);
            }
        } else {
            await publish(node, await dir.getFileHandle(name, {create: true}));
        }
    }

    async function rename(from, to) {
        const node = FS.lookupPath(to).node;
        const state = files.get(node);
        const replaced = state?.replaced;
        try {
            const [dir, name] = await parent(to);
            // Never dismantle a directory piecemeal before all its children
            // have copied. A single clean file can move without copying.
            if (state && !state.dirty && state.handle?.move) {
                try {
                    await state.handle.move(dir, name);
                    return true;
                } catch (error) {
                    if (!['NotSupportedError', 'InvalidModificationError'].includes(error.name)) throw error;
                }
            }
            await copy(node, dir, name);
            return false;
        } catch (error) {
            if (state) {
                FS.rename(to, from);
                if (replaced) {
                    replaced.parent.contents[replaced.name] = replaced;
                    FS.hashAddNode(replaced);
                }
            }
            throw error;
        } finally {
            if (state) state.replaced = undefined;
        }
    }

    // Return a thunk only for operations that actually need to suspend Wasm.
    function operation(op, path, other, fd) {
        if (op === 'close') {
            const stream = FS.getStream(fd);
            if (!home || !stream?.isWrite) return;
            const state = files.get(stream.node);
            if (!state?.dirty) return;
            path = FS.getPath(stream.node);
            // A removed or replaced file can still have an open descriptor.
            if (FS.analyzePath(path).object !== stream.node) return;
            return () => save(path, stream.node, state);
        }
        path = PATH_FS.resolve(path);
        const accessing = op === 'read' || op === 'stat' || op === 'truncate';
        if (accessing && path.startsWith('/miser/')) {
            const name = path.slice('/miser/'.length);
            if (Object.hasOwn(miserAssets, name) && (pendingAssets.has(name) || !FS.analyzePath(path).exists))
                return () => materialize(name);
        }
        if (!home || !path.startsWith('/opfs/')) return;
        if (accessing) {
            const state = files.get(FS.analyzePath(path).object);
            if (!state?.pending || op === 'truncate' || (op === 'stat' && state.size !== undefined)) return;
            return () => restore(path, state, op === 'stat');
        }
        return async () => {
            // MEMFS refuses cross-mount renames. Publish the destination
            // before removing the source, including Lisp's .new replacement.
            if (op === 'rename') {
                const target = PATH_FS.resolve(other);
                if (target === path) return;
                if (await rename(path, target)) return;
            }
            const [dir, name] = await parent(path);
            if (op === 'mkdir') await dir.getDirectoryHandle(name, {create: true});
            else await dir.removeEntry(name, {recursive: true});
        };
    }

    return {init, operation};
})();
