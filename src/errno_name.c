/*
 * The symbolic name of an errno value, such as EPERM, for a message that has
 * to name an error without its text: see reason() in cache_lock.c.
 */
#include "errno_name.h"

#include <errno.h>
#include <stddef.h>

#define NAME(e) [e] = #e

/*
 * Every name in <sys/errno.h>, each as earlier releases printed it, kept so
 * that a log reads the same across releases. EWOULDBLOCK is EAGAIN here, and
 * goes by that name.
 */
static const char *const names[] = {
    NAME(EPERM),         NAME(ENOENT),       NAME(ESRCH),           NAME(EINTR),
    NAME(EIO),           NAME(ENXIO),        NAME(E2BIG),           NAME(ENOEXEC),
    NAME(EBADF),         NAME(ECHILD),       NAME(EDEADLK),         NAME(ENOMEM),
    NAME(EACCES),        NAME(EFAULT),       NAME(ENOTBLK),         NAME(EBUSY),
    NAME(EEXIST),        NAME(EXDEV),        NAME(ENODEV),          NAME(ENOTDIR),
    NAME(EISDIR),        NAME(EINVAL),       NAME(ENFILE),          NAME(EMFILE),
    NAME(ENOTTY),        NAME(ETXTBSY),      NAME(EFBIG),           NAME(ENOSPC),
    NAME(ESPIPE),        NAME(EROFS),        NAME(EMLINK),          NAME(EPIPE),
    NAME(EDOM),          NAME(ERANGE),       NAME(EAGAIN),          NAME(EINPROGRESS),
    NAME(EALREADY),      NAME(ENOTSOCK),     NAME(EDESTADDRREQ),    NAME(EMSGSIZE),
    NAME(EPROTOTYPE),    NAME(ENOPROTOOPT),  NAME(EPROTONOSUPPORT), NAME(ESOCKTNOSUPPORT),
    NAME(ENOTSUP),       NAME(EPFNOSUPPORT), NAME(EAFNOSUPPORT),    NAME(EADDRINUSE),
    NAME(EADDRNOTAVAIL), NAME(ENETDOWN),     NAME(ENETUNREACH),     NAME(ENETRESET),
    NAME(ECONNABORTED),  NAME(ECONNRESET),   NAME(ENOBUFS),         NAME(EISCONN),
    NAME(ENOTCONN),      NAME(ESHUTDOWN),    NAME(ETOOMANYREFS),    NAME(ETIMEDOUT),
    NAME(ECONNREFUSED),  NAME(ELOOP),        NAME(ENAMETOOLONG),    NAME(EHOSTDOWN),
    NAME(EHOSTUNREACH),  NAME(ENOTEMPTY),    NAME(EPROCLIM),        NAME(EUSERS),
    NAME(EDQUOT),        NAME(ESTALE),       NAME(EREMOTE),         NAME(EBADRPC),
    NAME(ERPCMISMATCH),  NAME(EPROGUNAVAIL), NAME(EPROGMISMATCH),   NAME(EPROCUNAVAIL),
    NAME(ENOLCK),        NAME(ENOSYS),       NAME(EFTYPE),          NAME(EAUTH),
    NAME(ENEEDAUTH),     NAME(EPWROFF),      NAME(EDEVERR),         NAME(EOVERFLOW),
    NAME(EBADEXEC),      NAME(EBADARCH),     NAME(ESHLIBVERS),      NAME(EBADMACHO),
    NAME(ECANCELED),     NAME(EIDRM),        NAME(ENOMSG),          NAME(EILSEQ),
    NAME(ENOATTR),       NAME(EBADMSG),      NAME(EMULTIHOP),       NAME(ENODATA),
    NAME(ENOLINK),       NAME(ENOSR),        NAME(ENOSTR),          NAME(EPROTO),
    NAME(ETIME),         NAME(EOPNOTSUPP),   NAME(ENOPOLICY),       NAME(ENOTRECOVERABLE),
    NAME(EOWNERDEAD),    NAME(EQFULL),
/* Added in macOS 26's headers; the engine also builds with macOS 15's. */
#ifdef ENOTCAPABLE
    NAME(ENOTCAPABLE),
#endif
};

const char *errno_name(int error) {
    if (error > 0 && (size_t)error < sizeof names / sizeof names[0] && names[error] != NULL) {
        return names[error];
    }
    return "unknown error";
}
