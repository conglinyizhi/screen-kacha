#include <moonbit.h>

#ifdef _WIN32

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <process.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>

MOONBIT_FFI_EXPORT
int32_t moonbit_current_pid(void) {
  return (int32_t)_getpid();
}

MOONBIT_FFI_EXPORT
void moonbit_screen_kacha_exit(int32_t code) {
  exit((int)code);
}

MOONBIT_FFI_EXPORT
int32_t moonbit_clean_stale_frames(const char *dir, const char *prefix,
                                    const char *suffix) {
  if (dir == NULL || prefix == NULL || suffix == NULL) return -1;
  char pattern[4096];
  if (snprintf(pattern, sizeof(pattern), "%s/*", dir) >= (int)sizeof(pattern)) {
    return -1;
  }
  WIN32_FIND_DATAA fd;
  HANDLE h = FindFirstFileA(pattern, &fd);
  if (h == INVALID_HANDLE_VALUE) return -1;
  size_t plen = strlen(prefix);
  size_t slen = strlen(suffix);
  int32_t n = 0;
  do {
    if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) continue;
    size_t len = strlen(fd.cFileName);
    if (len < plen + slen) continue;
    if (strncmp(fd.cFileName, prefix, plen) != 0) continue;
    if (slen > 0 && strcmp(fd.cFileName + len - slen, suffix) != 0) continue;
    char full[4096];
    if ((size_t)snprintf(full, sizeof(full), "%s/%s", dir, fd.cFileName) >=
        sizeof(full)) {
      continue;
    }
    if (DeleteFileA(full)) n++;
  } while (FindNextFileA(h, &fd));
  FindClose(h);
  return n;
}

MOONBIT_FFI_EXPORT
int32_t moonbit_instance_lock(const char *dir) {
  char path[4096];
  int n = snprintf(path, sizeof(path), "%s/.instance-lock", dir);
  if (n < 0 || (size_t)n >= sizeof(path)) return -1;
  HANDLE h = CreateFileA(path, GENERIC_READ | GENERIC_WRITE,
                         FILE_SHARE_READ | FILE_SHARE_WRITE, NULL,
                         OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
  if (h == INVALID_HANDLE_VALUE) return -1;
  OVERLAPPED ov;
  memset(&ov, 0, sizeof(ov));
  if (!LockFileEx(h, LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, &ov)) {
    CloseHandle(h);
    return 0;
  }
  return 1;
}

MOONBIT_FFI_EXPORT
int64_t moonbit_mtime_ns(const char *path) {
  if (path == NULL || *path == '\0') return -1;
  WIN32_FILE_ATTRIBUTE_DATA fad;
  if (!GetFileAttributesExA(path, GetFileExInfoStandard, &fad)) return -1;
  ULARGE_INTEGER ull;
  ull.LowPart = fad.ftLastWriteTime.dwLowDateTime;
  ull.HighPart = fad.ftLastWriteTime.dwHighDateTime;
  /* Windows FILETIME epoch is 1601-01-01, Unix epoch is 1970-01-01 */
  const uint64_t EPOCH_DIFF_100NS = 116444736000000000ULL;
  if (ull.QuadPart < EPOCH_DIFF_100NS) return -1;
  return (int64_t)((ull.QuadPart - EPOCH_DIFF_100NS) * 100ULL);
}

MOONBIT_FFI_EXPORT
int32_t moonbit_pid_alive(int32_t pid) {
  if (pid <= 0) return 0;
  HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, (DWORD)pid);
  if (h == NULL) {
    return GetLastError() == ERROR_ACCESS_DENIED ? 1 : 0;
  }
  DWORD code = 0;
  BOOL ok = GetExitCodeProcess(h, &code);
  CloseHandle(h);
  return (ok && code == STILL_ACTIVE) ? 1 : 0;
}

MOONBIT_FFI_EXPORT
int32_t moonbit_kill_term(int32_t pid) {
  if (pid <= 0) return -EINVAL;
  HANDLE h = OpenProcess(PROCESS_TERMINATE, FALSE, (DWORD)pid);
  if (h == NULL) return -EPERM;
  BOOL ok = TerminateProcess(h, 1);
  CloseHandle(h);
  return ok ? 0 : -EPERM;
}

MOONBIT_FFI_EXPORT
int32_t moonbit_cpu_count(void) {
  SYSTEM_INFO si;
  GetSystemInfo(&si);
  return si.dwNumberOfProcessors > 0 ? (int32_t)si.dwNumberOfProcessors : 1;
}

#else

#include <dirent.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <sys/file.h>
#include <errno.h>
#include <signal.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <fcntl.h>
#include <unistd.h>

/* 当前进程号。文件名里带上它，跨进程就不会撞。 */
MOONBIT_FFI_EXPORT
int32_t moonbit_current_pid(void) {
  return (int32_t)getpid();
}

/* 以指定退出码结束进程。
 *
 * 用在「监听已经不可用、只能靠 systemd 重启」这类地方。之前的写法是从
 * accept 循环里 break 出来，进程以 0 正常收工，而单元写的是 Restart=on-failure，
 * 于是服务静默消失，日志里只有启动那两行。 */
MOONBIT_FFI_EXPORT
void moonbit_screen_kacha_exit(int32_t code) {
  exit((int)code);
}

/* 删掉目录里匹配「前缀 + 后缀」的文件，返回删掉的个数。
 *
 * 两处用途：上次运行留下的原始帧（`<shot 的 basename>.<序号>.bgra`，序号每
 * 进程从 1 重来，跑过几千号的那些再也不会被覆盖），以及被 kill 时没来得及删
 * 的临时输出（`out-*`）。帧每张 8MB，而 `/run` 是内存盘。 */
MOONBIT_FFI_EXPORT
int32_t moonbit_clean_stale_frames(const char *dir, const char *prefix,
                                    const char *suffix) {
  if (dir == NULL || prefix == NULL || suffix == NULL) return -1;
  DIR *d = opendir(dir);
  if (d == NULL) return -1;
  size_t plen = strlen(prefix);
  size_t slen = strlen(suffix);
  int32_t n = 0;
  struct dirent *e;
  while ((e = readdir(d)) != NULL) {
    size_t len = strlen(e->d_name);
    if (len < plen + slen) continue;
    if (strncmp(e->d_name, prefix, plen) != 0) continue;
    if (slen > 0 && strcmp(e->d_name + len - slen, suffix) != 0) continue;
    char full[4096];
    if ((size_t)snprintf(full, sizeof(full), "%s/%s", dir, e->d_name) >=
        sizeof(full)) {
      continue;
    }
    if (remove(full) == 0) n++;
  }
  closedir(d);
  return n;
}

/* 帧目录上的实例锁。
 *
 * 返回 1 = 拿到了锁（本机没有别的实例），0 = 锁在别人手里，-1 = 出错。
 * fd 故意不关：进程活着锁就在，退出时内核自动释放，不会留下需要清理的锁文件。
 *
 * 为什么需要它：端口被占时服务会往上找空口，如果占着端口的是「自己」——
 * 比如手滑起了第二份、或者 unit 和手动启动同时存在——第二份会绑到隔壁端口，
 * 然后两个进程抢同一份帧目录和同一份临时文件。先加锁就杜绝了这条路径，
 * 拿到锁之后端口还被占，那一定是外人占的，换口才是对的。 */
MOONBIT_FFI_EXPORT
int32_t moonbit_instance_lock(const char *dir) {
  char path[4096];
  int n = snprintf(path, sizeof(path), "%s/.instance-lock", dir);
  if (n < 0 || (size_t)n >= sizeof(path)) return -1;
  int fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
  if (fd < 0) return -1;
  if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
    close(fd);
    return 0;
  }
  /* 拿到就揣着，进程结束时内核回收 */
  return 1;
}

/* 文件的修改时间（纳秒，自 epoch）；读不到返回 -1。
 *
 * 用途：portal.node 被重写过没有。用 C 是因为只要一个能比大小的整数，
 * 走 MoonBit 的 @fs.mtime 还得拆元组、跨一层异步，判定的形状反而被搅乱。
 *
 * -1 同时表示「当时文件还不存在」，两种情况处理一样：现在有就算新的。 */
MOONBIT_FFI_EXPORT
int64_t moonbit_mtime_ns(const char *path) {
  if (path == NULL || *path == '\0') return -1;
  struct stat st;
  if (stat(path, &st) != 0) return -1;
#ifdef __APPLE__
  return (int64_t)st.st_mtimespec.tv_sec * 1000000000LL +
         (int64_t)st.st_mtimespec.tv_nsec;
#else
  return (int64_t)st.st_mtim.tv_sec * 1000000000LL +
         (int64_t)st.st_mtim.tv_nsec;
#endif
}

/* 这个 pid 还在不在（kill -0）。返回 1 在、0 不在。
 *
 * pid <= 0 一律当不在：0 和负数在 kill(2) 里表示「进程组」，
 * 拿它们去探活等于问「这一组里还有活人吗」，答案会被当成某一个人的。
 *
 * EPERM 算在：进程活着，只是不归我们管。心跳记录里的 pid 一定是自己人，
 * 但「在」是更安全的答案 —— 别把活着的进程当成死的去清场。 */
MOONBIT_FFI_EXPORT
int32_t moonbit_pid_alive(int32_t pid) {
  if (pid <= 0) return 0;
  if (kill((pid_t)pid, 0) == 0) return 1;
  return errno == EPERM ? 1 : 0;
}

/* 给坐标进程发 SIGTERM。成功 0，失败 -errno。
 *
 * 同样守着 pid > 0：往 0 或负数发信号会打到整个进程组，
 * 那种 bug 在服务里发作起来就是「把自己和半张桌面一起关了」。 */
MOONBIT_FFI_EXPORT
int32_t moonbit_kill_term(int32_t pid) {
  if (pid <= 0) return -EINVAL;
  if (kill((pid_t)pid, SIGTERM) == 0) return 0;
  return -errno;
}

/* 在线 CPU 数，至少给 1。
 *
 * loadavg 那条兜底要拿它换算「每核多少个排队进程」，
 * 除零会把这个判断变成一个永远为真的高压力。 */
MOONBIT_FFI_EXPORT
int32_t moonbit_cpu_count(void) {
  long n = sysconf(_SC_NPROCESSORS_ONLN);
  return n > 0 ? (int32_t)n : 1;
}

#endif
