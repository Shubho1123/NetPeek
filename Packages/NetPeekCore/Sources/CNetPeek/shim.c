#include "include/CNetPeek.h"

int cnp_ctl_id(int fd, const char *name, uint32_t *ctl_id_out) {
    struct ctl_info info;
    memset(&info, 0, sizeof(info));
    strlcpy(info.ctl_name, name, sizeof(info.ctl_name));
    if (ioctl(fd, CTLIOCGINFO, &info) == -1) {
        return -1;
    }
    *ctl_id_out = info.ctl_id;
    return 0;
}
