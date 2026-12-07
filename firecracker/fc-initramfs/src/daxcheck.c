// daxcheck <file>...: print STATX_ATTR_DAX per file; exit 1 if any file lacks it.
#define _GNU_SOURCE
#include <fcntl.h>
#include <stdio.h>
#include <sys/stat.h>
#ifndef STATX_ATTR_DAX
#define STATX_ATTR_DAX 0x00200000
#endif
int main(int argc, char **argv) {
  int rc = 0;
  for (int i = 1; i < argc; i++) {
    struct statx st;
    if (statx(AT_FDCWD, argv[i], AT_SYMLINK_NOFOLLOW, STATX_BASIC_STATS, &st)) { perror(argv[i]); rc = 1; continue; }
    int known = !!(st.stx_attributes_mask & STATX_ATTR_DAX), dax = !!(st.stx_attributes & STATX_ATTR_DAX);
    printf("DAXCHECK %s dax=%d mask_known=%d size=%llu ino=%llu\n", argv[i], dax, known,
           (unsigned long long)st.stx_size, (unsigned long long)st.stx_ino);
    if (!dax) rc = 1;
  }
  return rc;
}
