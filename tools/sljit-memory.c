/* sljit-memory.c -- SLJIT with Miser's memory for native code.
 *
 * On Linux and Windows this is compiled in place of sljitLir.c. Code is
 * written through one mapping of some shared memory and run through
 * another, so that blocks can share pages and no page is writable and
 * executable at one address. SLJIT's own allocator of this kind has no
 * Windows version, and on Linux it writes a temporary file when the
 * kernel refuses a memory file. Miser doesn't write files that the
 * program didn't ask for, so the chunks of memory come from here and
 * only the packing of blocks into them is SLJIT's. When the system
 * refuses, there is no memory for code and jit.c turns the JIT off.
 */

#ifdef _WIN32
#include <windows.h>
#else
#define _GNU_SOURCE /* syscall */
#include <errno.h>
#include <pthread.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <unistd.h>
#endif

#define SLJIT_EXECUTABLE_ALLOCATOR 0
#define SLJIT_MALLOC_EXEC(size, data) sljit_malloc_exec(size)
#define SLJIT_FREE_EXEC(ptr, data) sljit_free_exec(ptr)
/* SLJIT asks for the offset before it checks that there was memory. */
#define SLJIT_EXEC_OFFSET(code) ((code) ? sljit_exec_offset(code) : 0)
#include "sljitLir.h"

void *sljit_malloc_exec(sljit_uw size);
void sljit_free_exec(void *ptr);
void sljit_free_unused_memory_exec(void);
sljit_sw sljit_exec_offset(void *code);

#include "sljitLir.c"

/* What sljitExecAllocatorCore.c expects of its includer. */
#define SLJIT_HAS_CHUNK_HEADER
#define SLJIT_HAS_EXECUTABLE_OFFSET

struct sljit_chunk_header {
    void *executable;
};

#ifdef _WIN32

static SRWLOCK allocator_lock = SRWLOCK_INIT;

#define SLJIT_ALLOCATOR_LOCK() AcquireSRWLockExclusive(&allocator_lock)
#define SLJIT_ALLOCATOR_UNLOCK() ReleaseSRWLockExclusive(&allocator_lock)

/* The memory is a section backed by the paging file. Its two views keep
 * it alive once the handle is closed. */
static struct sljit_chunk_header *alloc_chunk(sljit_uw size)
{
    struct sljit_chunk_header *chunk = NULL;
    HANDLE section = CreateFileMappingW(INVALID_HANDLE_VALUE, NULL, PAGE_EXECUTE_READWRITE,
                                        (DWORD)((unsigned long long)size >> 32), (DWORD)size, NULL);

    if (section == NULL) {
        return NULL;
    }
    chunk = MapViewOfFile(section, FILE_MAP_READ | FILE_MAP_WRITE, 0, 0, size);
    if (chunk != NULL) {
        chunk->executable = MapViewOfFile(section, FILE_MAP_READ | FILE_MAP_EXECUTE, 0, 0, size);
        if (chunk->executable == NULL) {
            UnmapViewOfFile(chunk);
            chunk = NULL;
        }
    }
    CloseHandle(section);
    return chunk;
}

static void free_chunk(void *chunk, sljit_uw size)
{
    struct sljit_chunk_header *header = (struct sljit_chunk_header *)chunk - 1;

    (void)size;
    UnmapViewOfFile(header->executable);
    UnmapViewOfFile(header);
}

#else

static pthread_mutex_t allocator_lock = PTHREAD_MUTEX_INITIALIZER;

#define SLJIT_ALLOCATOR_LOCK() pthread_mutex_lock(&allocator_lock)
#define SLJIT_ALLOCATOR_UNLOCK() pthread_mutex_unlock(&allocator_lock)

#ifndef MFD_CLOEXEC
#define MFD_CLOEXEC 1U
#endif
#ifndef MFD_NOEXEC_SEAL
#define MFD_NOEXEC_SEAL 8U
#endif

/* The file is never run as a program, only mapped. Saying so satisfies
 * vm.memfd_noexec=2. Linux before 6.3 rejects the flag. The system call
 * is made directly because glibc before 2.27 has no memfd_create. */
static int memory_file(void)
{
    int fd = (int)syscall(SYS_memfd_create, "miser-jit", MFD_CLOEXEC | MFD_NOEXEC_SEAL);

    if (fd < 0 && errno == EINVAL) {
        fd = (int)syscall(SYS_memfd_create, "miser-jit", MFD_CLOEXEC);
    }
    return fd;
}

static struct sljit_chunk_header *alloc_chunk(sljit_uw size)
{
    struct sljit_chunk_header *chunk = NULL;
    int fd = memory_file();

    if (fd < 0) {
        return NULL;
    }
    if (ftruncate(fd, (off_t)size) == 0) {
        void *writable = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);

        if (writable != MAP_FAILED) {
            void *executable = mmap(NULL, size, PROT_READ | PROT_EXEC, MAP_SHARED, fd, 0);

            if (executable == MAP_FAILED) {
                munmap(writable, size);
            } else {
                chunk = writable;
                chunk->executable = executable;
            }
        }
    }
    close(fd);
    return chunk;
}

static void free_chunk(void *chunk, sljit_uw size)
{
    struct sljit_chunk_header *header = (struct sljit_chunk_header *)chunk - 1;

    munmap(header->executable, size);
    munmap(header, size);
}

#endif

#include "allocator_src/sljitExecAllocatorCore.c"
