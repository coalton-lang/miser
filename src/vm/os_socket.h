/* os_socket.h -- Socket address conversion shared by os_posix.c and
 * os_win32.c, included after the platform's socket headers. */

#ifndef MISER_OS_SOCKET_H
#define MISER_OS_SOCKET_H

#ifdef _WIN32
typedef ADDRINFOW os_addrinfo;
#else
typedef struct addrinfo os_addrinfo;
#endif

union address {
    struct sockaddr sa;
    struct sockaddr_in in;
    struct sockaddr_in6 in6;
    struct sockaddr_storage ss;
};

static socklen_t to_sockaddr(const struct os_address *a, union address *u)
{
    memset(u, 0, sizeof *u);
    if (a->length == 16) {
        u->in6.sin6_family = AF_INET6;
        u->in6.sin6_port = htons((unsigned short)a->port);
        memcpy(&u->in6.sin6_addr, a->bytes, 16);
        return (socklen_t)sizeof u->in6;
    }
    u->in.sin_family = AF_INET;
    u->in.sin_port = htons((unsigned short)a->port);
    memcpy(&u->in.sin_addr, a->bytes, 4);
    return (socklen_t)sizeof u->in;
}

static int from_sockaddr(const union address *u, struct os_address *a)
{
    memset(a, 0, sizeof *a);
    if (u->sa.sa_family == AF_INET6) {
        memcpy(a->bytes, &u->in6.sin6_addr, 16);
        a->length = 16;
        a->port = ntohs(u->in6.sin6_port);
        return 0;
    }
    if (u->sa.sa_family == AF_INET) {
        memcpy(a->bytes, &u->in.sin_addr, 4);
        a->length = 4;
        a->port = ntohs(u->in.sin_port);
        return 0;
    }
    return -1;
}

static int collect_addresses(const os_addrinfo *found, struct os_address **list, size_t *count)
{
    const os_addrinfo *p;
    size_t n = 0;

    for (p = found; p; p = p->ai_next) {
        n++;
    }
    *list = malloc(n * sizeof **list + 1);
    if (!*list) {
        return -1;
    }
    for (p = found; p; p = p->ai_next) {
        union address u;

        if ((p->ai_family == AF_INET || p->ai_family == AF_INET6) && p->ai_addrlen <= sizeof u) {
            memcpy(&u, p->ai_addr, p->ai_addrlen);
            if (u.sa.sa_family == AF_INET6 && u.in6.sin6_scope_id != 0) {
                continue;
            }
            if (from_sockaddr(&u, &(*list)[*count]) == 0) {
                (*count)++;
            }
        }
    }
    return 0;
}

#endif
