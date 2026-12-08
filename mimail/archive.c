// zstd compression and advisory locking for MiMail's archive. Kept in C
// because Odin's standard library ships inflate/deflate readers but no zstd
// compressor and no flock wrapper.
#include <fcntl.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/file.h>
#include <unistd.h>
#include <zstd.h>

size_t mm_zstd_compress_bound(size_t src_len) {
  return ZSTD_compressBound(src_len);
}

size_t mm_zstd_compress(void *dst, size_t dst_cap, const void *src, size_t src_len, int level) {
  size_t n = ZSTD_compress(dst, dst_cap, src, src_len, level);
  return ZSTD_isError(n) ? 0 : n;
}

long long mm_zstd_content_size(const void *src, size_t src_len) {
  unsigned long long n = ZSTD_getFrameContentSize(src, src_len);
  if (n == ZSTD_CONTENTSIZE_ERROR || n == ZSTD_CONTENTSIZE_UNKNOWN) {
    return -1;
  }
  if (n > (unsigned long long)INT64_MAX) {
    return -1;
  }
  return (long long)n;
}

size_t mm_zstd_decompress(void *dst, size_t dst_cap, const void *src, size_t src_len) {
  size_t n = ZSTD_decompress(dst, dst_cap, src, src_len);
  return ZSTD_isError(n) ? 0 : n;
}

const char *mm_zstd_error(void) {
  return "zstd operation failed";
}

int mm_lock_exclusive(const char *path) {
  int fd = open(path, O_RDWR | O_CREAT, 0644);
  if (fd < 0) {
    return -1;
  }
  if (flock(fd, LOCK_EX) != 0) {
    close(fd);
    return -1;
  }
  return fd;
}

void mm_unlock(int fd) {
  if (fd >= 0) {
    flock(fd, LOCK_UN);
    close(fd);
  }
}
