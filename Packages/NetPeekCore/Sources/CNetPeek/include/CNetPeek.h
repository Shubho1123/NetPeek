#ifndef CNETPEEK_H
#define CNETPEEK_H

// C shim for NetPeekCore.
//
// Two jobs:
//  1. Pull in system headers whose contents Swift cannot import directly
//     (libproc, proc_info, kernel-control sockets, routing sysctl).
//  2. Define the *wire structs* for the private "ntstat" kernel interface
//     (com.apple.network.statistics control socket). These structs are not
//     in the public SDK; layouts follow xnu's bsd/net/ntstat.h (Apple OSS).
//     Defining them in C — with xnu's own alignment attributes — guarantees
//     our layout matches the kernel ABI without hand-counted offsets.
//     Receive-side parsing in Swift is deliberately adaptive (offsets keyed
//     off message length) to tolerate layout drift across macOS releases.

#include <stdint.h>
#include <string.h>
#include <sys/types.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <sys/ioctl.h>
#include <sys/kern_control.h>
#include <sys/sys_domain.h>
#include <sys/proc_info.h>
#include <libproc.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/route.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <uuid/uuid.h>

// ---------------------------------------------------------------------------
// Kernel control socket helpers
// ---------------------------------------------------------------------------

/// The kernel control providing per-flow network statistics (used by nettop).
#define CNP_NET_STAT_CONTROL_NAME "com.apple.network.statistics"

// Socket-domain constants re-exported as typed constants; the underlying
// macros do not import into Swift reliably.
static const int32_t CNP_PF_SYSTEM        = PF_SYSTEM;
static const int32_t CNP_SYSPROTO_CONTROL = SYSPROTO_CONTROL;
static const int32_t CNP_AF_SYS_CONTROL   = AF_SYS_CONTROL;

/// Resolve a kernel control name to its control ID.
/// Wraps ioctl(CTLIOCGINFO), which is a macro Swift cannot call.
/// Returns 0 on success, -1 on failure (errno set).
int cnp_ctl_id(int fd, const char *_Nonnull name, uint32_t *_Nonnull ctl_id_out);

// ---------------------------------------------------------------------------
// ntstat wire structs (private interface; layouts per xnu bsd/net/ntstat.h)
// ---------------------------------------------------------------------------

typedef struct {
    uint64_t context __attribute__((aligned(8)));
    uint32_t type;
    uint16_t length;
    uint16_t flags;
} cnp_nstat_msg_hdr; // 16 bytes

/// NSTAT_MSG_TYPE_ADD_ALL_SRCS request.
///
/// Field order is provider-AT-offset-32, empirically confirmed against the
/// live kernel during M0 (a provider-offset sweep: only offset 32 with
/// total length >= 56 yields SUCCESS + SRC_ADDED; other orders return
/// EINVAL/ENOENT). Matches xnu bsd/net/ntstat.h:
///     { hdr; u64 filter; u64 events; u32 provider; pid_t pid; uuid_t uuid }
/// Zeroed filter/events/pid/uuid = "all sources, no event subscription".
typedef struct {
    cnp_nstat_msg_hdr hdr;      // @0,  16 bytes
    uint64_t filter;            // @16
    uint64_t events;            // @24
    uint32_t provider;          // @32
    int32_t  filter_pid;        // @36
    uuid_t   filter_uuid;       // @40
} cnp_nstat_msg_add_all_srcs;   // 56 bytes

/// Shared shape for NSTAT_MSG_TYPE_QUERY_SRC and NSTAT_MSG_TYPE_GET_SRC_DESC.
typedef struct {
    cnp_nstat_msg_hdr hdr;
    uint64_t srcref __attribute__((aligned(8)));
} cnp_nstat_msg_src_req; // 24 bytes

#endif /* CNETPEEK_H */
