# SPDX-License-Identifier: AGPL-3.0-or-later
# Copies each line of nginx's output to this process's stdout (the container log) and to a spool file
# that the log collector reads. At `max` bytes the spool moves to <spool>.1, replacing the older one.
# The container log comes first, so a full disk never costs it a line.
#
#   awk -v spool=/tmp/quipman-logs/web.log -v max=20000000 -f spool.awk
BEGIN {
    size = 0
    cmd = "wc -c < '" spool "' 2>/dev/null"
    if ((cmd | getline s) > 0) size = s + 0
    close(cmd)
}
{
    print
    fflush()
    print >> spool
    fflush(spool)
    size += length($0) + 1
    if (size >= max) {
        close(spool)
        system("mv -f '" spool "' '" spool ".1'")
        size = 0
    }
}
