// 托盘系统级原语：Windows 用 Win32 API，Unix 用 POSIX/shell。
#include <moonbit.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <shellapi.h>
#include <process.h>
#include <winhttp.h>
#pragma comment(lib, "shell32.lib")
#pragma comment(lib, "user32.lib")
#pragma comment(lib, "winhttp.lib")

static wchar_t *utf8_to_wide(const char *s) {
  if (!s) return NULL;
  int n = MultiByteToWideChar(CP_UTF8, 0, s, -1, NULL, 0);
  if (n <= 0) return NULL;
  wchar_t *w = (wchar_t *)malloc((size_t)n * sizeof(wchar_t));
  if (!w) return NULL;
  MultiByteToWideChar(CP_UTF8, 0, s, -1, w, n);
  return w;
}

MOONBIT_FFI_EXPORT
int moonbit_screen_kacha_run(const char *cmd) {
  if (!cmd) return -EINVAL;
  wchar_t *wcmd = utf8_to_wide(cmd);
  if (!wcmd) return -ENOMEM;
  STARTUPINFOW si;
  PROCESS_INFORMATION pi;
  memset(&si, 0, sizeof(si));
  si.cb = sizeof(si);
  si.dwFlags = STARTF_USESHOWWINDOW;
  si.wShowWindow = SW_HIDE;
  memset(&pi, 0, sizeof(pi));
  wchar_t full[4096];
  _snwprintf(full, sizeof(full) / sizeof(full[0]), L"cmd.exe /c %s", wcmd);
  free(wcmd);
  if (!CreateProcessW(NULL, full, NULL, NULL, FALSE, CREATE_NO_WINDOW | DETACHED_PROCESS, NULL, NULL, &si, &pi)) {
    return -1;
  }
  CloseHandle(pi.hThread);
  CloseHandle(pi.hProcess);
  return 0;
}

MOONBIT_FFI_EXPORT
int moonbit_screen_kacha_capture(const char *cmd, uint8_t *buf, int32_t len) {
  if (!cmd || !buf || len <= 0) return -EINVAL;
  FILE *fp = _popen(cmd, "rb");
  if (!fp) return -EIO;
  size_t n = fread(buf, 1, (size_t)len - 1, fp);
  _pclose(fp);
  buf[n] = 0;
  return (int)n;
}

MOONBIT_FFI_EXPORT
void moonbit_screen_kacha_exit(int32_t code) {
  _exit(code);
}

MOONBIT_FFI_EXPORT
int32_t moonbit_screen_kacha_pid(void) {
  return (int32_t)_getpid();
}

int moonbit_screen_kacha_run_status(const char *cmd) {
  if (!cmd) return -1;
  return system(cmd);
}

MOONBIT_FFI_EXPORT
void moonbit_screen_kacha_watch_stop(void) {}

MOONBIT_FFI_EXPORT
int32_t moonbit_screen_kacha_should_stop(void) { return 0; }

MOONBIT_FFI_EXPORT
void moonbit_screen_kacha_sleep_ms(int32_t ms) {
  if (ms > 0) Sleep((DWORD)ms);
}

MOONBIT_FFI_EXPORT
int32_t moonbit_screen_kacha_open_url(const char *url) {
  if (!url) return -1;
  wchar_t *wurl = utf8_to_wide(url);
  if (!wurl) return -1;
  HINSTANCE r = ShellExecuteW(NULL, L"open", wurl, NULL, NULL, SW_SHOWNORMAL);
  free(wurl);
  return ((INT_PTR)r > 32) ? 0 : -1;
}

MOONBIT_FFI_EXPORT
int32_t moonbit_screen_kacha_read_file(const char *path, uint8_t *buf, int32_t cap) {
  if (!path || !buf || cap <= 0) return -1;
  FILE *f = fopen(path, "rb");
  if (!f) return -1;
  size_t n = fread(buf, 1, (size_t)cap - 1, f);
  int eof = feof(f);
  fclose(f);
  if (!eof && n >= (size_t)cap - 1) return -2;
  buf[n] = 0;
  return (int32_t)n;
}

MOONBIT_FFI_EXPORT
int32_t moonbit_screen_kacha_http_get(int32_t port, const char *path, uint8_t *buf, int32_t cap) {
  if (!path || !buf || cap <= 0 || port <= 0) return -1;
  wchar_t *wpath = utf8_to_wide(path);
  if (!wpath) return -1;
  HINTERNET sess = WinHttpOpen(L"screen-kacha-tray/1.0", WINHTTP_ACCESS_TYPE_NO_PROXY, WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
  if (!sess) { free(wpath); return -1; }
  WinHttpSetTimeouts(sess, 1000, 1000, 1000, 1500);
  HINTERNET conn = WinHttpConnect(sess, L"127.0.0.1", (INTERNET_PORT)port, 0);
  if (!conn) { WinHttpCloseHandle(sess); free(wpath); return -1; }
  HINTERNET req = WinHttpOpenRequest(conn, L"GET", wpath, NULL, WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES, 0);
  free(wpath);
  if (!req) { WinHttpCloseHandle(conn); WinHttpCloseHandle(sess); return -1; }
  int32_t total = -1;
  if (WinHttpSendRequest(req, WINHTTP_NO_ADDITIONAL_HEADERS, 0, WINHTTP_NO_REQUEST_DATA, 0, 0, 0) &&
      WinHttpReceiveResponse(req, NULL)) {
    total = 0;
    while (total < cap - 1) {
      DWORD avail = 0;
      if (!WinHttpQueryDataAvailable(req, &avail) || avail == 0) break;
      DWORD want = (DWORD)(cap - 1 - total);
      if (avail < want) want = avail;
      DWORD got = 0;
      if (!WinHttpReadData(req, buf + total, want, &got) || got == 0) break;
      total += (int32_t)got;
    }
    buf[total] = 0;
  }
  WinHttpCloseHandle(req);
  WinHttpCloseHandle(conn);
  WinHttpCloseHandle(sess);
  return total;
}


/* 子进程管理（Win32）：托盘负责拉起并看管同目录下的 screen-kacha.exe。 */
static HANDLE g_svc_proc = NULL;
static int32_t g_svc_pid = 0;

MOONBIT_FFI_EXPORT
int32_t moonbit_screen_kacha_sibling_exe(uint8_t *buf, int32_t cap) {
  if (!buf || cap <= 0) return -1;
  wchar_t self_w[4096];
  DWORD n = GetModuleFileNameW(NULL, self_w, 4096);
  if (n == 0 || n >= 4096) return -1;
  wchar_t *slash = wcsrchr(self_w, L'\\');
  if (!slash) return -1;
  *(slash + 1) = L'\0';
  wchar_t target_w[4096];
  _snwprintf(target_w, 4096, L"%sscreen-kacha.exe", self_w);
  int u = WideCharToMultiByte(CP_UTF8, 0, target_w, -1, (char *)buf, cap, NULL, NULL);
  return (u > 0) ? (u - 1) : -1;
}

MOONBIT_FFI_EXPORT
int32_t moonbit_screen_kacha_spawn_service(const char *exe, int32_t port) {
  if (!exe || !*exe || port <= 0) return -1;
  if (g_svc_proc != NULL) {
    DWORD code = 0;
    if (GetExitCodeProcess(g_svc_proc, &code) && code == STILL_ACTIVE) {
      return g_svc_pid;
    }
    CloseHandle(g_svc_proc);
    g_svc_proc = NULL;
    g_svc_pid = 0;
  }
  wchar_t *wexe = utf8_to_wide(exe);
  if (!wexe) return -1;
  wchar_t cmdline[4096];
  _snwprintf(cmdline, 4096, L"\"%s\" --port %d", wexe, (int)port);
  free(wexe);
  STARTUPINFOW si;
  PROCESS_INFORMATION pi;
  memset(&si, 0, sizeof(si));
  si.cb = sizeof(si);
  si.dwFlags = STARTF_USESHOWWINDOW;
  si.wShowWindow = SW_HIDE;
  memset(&pi, 0, sizeof(pi));
  if (!CreateProcessW(NULL, cmdline, NULL, NULL, FALSE, CREATE_NO_WINDOW, NULL, NULL, &si, &pi)) {
    return -1;
  }
  CloseHandle(pi.hThread);
  g_svc_proc = pi.hProcess;
  g_svc_pid = (int32_t)pi.dwProcessId;
  return g_svc_pid;
}

MOONBIT_FFI_EXPORT
int32_t moonbit_screen_kacha_stop_service(void) {
  if (g_svc_proc == NULL) return 0;
  DWORD code = 0;
  if (GetExitCodeProcess(g_svc_proc, &code) && code == STILL_ACTIVE) {
    TerminateProcess(g_svc_proc, 0);
    WaitForSingleObject(g_svc_proc, 2000);
  }
  CloseHandle(g_svc_proc);
  g_svc_proc = NULL;
  g_svc_pid = 0;
  return 0;
}

MOONBIT_FFI_EXPORT
int32_t moonbit_screen_kacha_service_alive(void) {
  if (g_svc_proc == NULL) return 0;
  DWORD code = 0;
  if (GetExitCodeProcess(g_svc_proc, &code) && code == STILL_ACTIVE) return 1;
  return 0;
}

/* 后台线程弹 MessageBoxW，不阻塞托盘主循环。 */
typedef struct {
  wchar_t *title;
  wchar_t *body;
  UINT flags;
} msgbox_args_t;

static DWORD WINAPI msgbox_thread(LPVOID param) {
  msgbox_args_t *a = (msgbox_args_t *)param;
  if (a) {
    MessageBoxW(NULL, a->body ? a->body : L"", a->title ? a->title : L"", a->flags);
    free(a->title);
    free(a->body);
    free(a);
  }
  return 0;
}

MOONBIT_FFI_EXPORT
void moonbit_screen_kacha_async_dialog(const char *title, const char *body, int32_t is_error) {
  msgbox_args_t *a = (msgbox_args_t *)calloc(1, sizeof(msgbox_args_t));
  if (!a) return;
  a->title = utf8_to_wide(title ? title : "");
  a->body = utf8_to_wide(body ? body : "");
  a->flags = (is_error ? MB_ICONERROR : MB_ICONINFORMATION) | MB_OK | MB_SETFOREGROUND;
  HANDLE th = CreateThread(NULL, 0, msgbox_thread, a, 0, NULL);
  if (th) {
    CloseHandle(th);
  } else {
    free(a->title);
    free(a->body);
    free(a);
  }
}
#else

#include <fcntl.h>
#include <signal.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>

MOONBIT_FFI_EXPORT
int moonbit_screen_kacha_run(const char *cmd) {
  if (!cmd) return -EINVAL;
  pid_t pid = fork();
  if (pid < 0) return -errno;
  if (pid == 0) {
    setsid();
    pid_t inner = fork();
    if (inner != 0) _exit(0);
    long max_fd = sysconf(_SC_OPEN_MAX);
    if (max_fd < 0 || max_fd > 4096) max_fd = 4096;
    for (int fd = 3; fd < max_fd; fd++) close(fd);
    execl("/bin/sh", "sh", "-c", cmd, (char *)NULL);
    _exit(127);
  }
  int status = 0;
  waitpid(pid, &status, 0);
  return 0;
}

MOONBIT_FFI_EXPORT
int moonbit_screen_kacha_capture(const char *cmd, uint8_t *buf, int32_t len) {
  if (!cmd || !buf || len <= 0) return -EINVAL;
  FILE *fp = popen(cmd, "r");
  if (!fp) return -errno;
  size_t n = fread(buf, 1, (size_t)len - 1, fp);
  pclose(fp);
  buf[n] = 0;
  return (int)n;
}

MOONBIT_FFI_EXPORT
void moonbit_screen_kacha_exit(int32_t code) {
  _exit(code);
}

MOONBIT_FFI_EXPORT
int32_t moonbit_screen_kacha_pid(void) {
  return (int32_t)getpid();
}

int moonbit_screen_kacha_run_status(const char *cmd) {
  int rc = system(cmd);
  if (rc == -1) return -1;
  if (WIFEXITED(rc)) return WEXITSTATUS(rc);
  return -2;
}

static volatile sig_atomic_t g_stop = 0;

static void on_stop_signal(int sig) {
  (void)sig;
  g_stop = 1;
}

MOONBIT_FFI_EXPORT
void moonbit_screen_kacha_watch_stop(void) {
  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_handler = on_stop_signal;
  sigemptyset(&sa.sa_mask);
  sa.sa_flags = 0;
  sigaction(SIGTERM, &sa, NULL);
  sigaction(SIGINT, &sa, NULL);
}

MOONBIT_FFI_EXPORT
int32_t moonbit_screen_kacha_should_stop(void) { return g_stop ? 1 : 0; }

MOONBIT_FFI_EXPORT
void moonbit_screen_kacha_sleep_ms(int32_t ms) {
  if (ms > 0) usleep((useconds_t)ms * 1000u);
}

MOONBIT_FFI_EXPORT
int32_t moonbit_screen_kacha_open_url(const char *url) {
  if (!url) return -1;
  char cmd[2048];
#ifdef __APPLE__
  snprintf(cmd, sizeof(cmd), "open \"%s\"", url);
#else
  snprintf(cmd, sizeof(cmd), "xdg-open \"%s\"", url);
#endif
  return moonbit_screen_kacha_run(cmd);
}

MOONBIT_FFI_EXPORT
int32_t moonbit_screen_kacha_read_file(const char *path, uint8_t *buf, int32_t cap) {
  if (!path || !buf || cap <= 0) return -1;
  FILE *f = fopen(path, "rb");
  if (!f) return -1;
  size_t n = fread(buf, 1, (size_t)cap - 1, f);
  int eof = feof(f);
  fclose(f);
  if (!eof && n >= (size_t)cap - 1) return -2;
  buf[n] = 0;
  return (int32_t)n;
}

MOONBIT_FFI_EXPORT
int32_t moonbit_screen_kacha_http_get(int32_t port, const char *path, uint8_t *buf, int32_t cap) {
  if (!path || !buf || cap <= 0 || port <= 0) return -1;
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return -1;
  struct timeval tv;
  tv.tv_sec = 2;
  tv.tv_usec = 0;
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
  struct sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_port = htons((uint16_t)port);
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
    close(fd);
    return -1;
  }
  char req[512];
  int rn = snprintf(req, sizeof(req), "GET %s HTTP/1.0\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n", path);
  if (rn <= 0 || send(fd, req, (size_t)rn, 0) != rn) {
    close(fd);
    return -1;
  }
  char raw[8192];
  int total = 0;
  while (total < (int)sizeof(raw) - 1) {
    ssize_t r = recv(fd, raw + total, sizeof(raw) - 1 - (size_t)total, 0);
    if (r <= 0) break;
    total += (int)r;
  }
  close(fd);
  raw[total] = 0;
  char *body = strstr(raw, "\r\n\r\n");
  if (!body) return -1;
  body += 4;
  int blen = (int)(raw + total - body);
  // 服务端（crescent）即使面对 HTTP/1.0 也会回 Transfer-Encoding: chunked，
  // 正文前后带 `<hex>\r\n...\r\n0\r\n\r\n`，不解 chunked 会导致 @json.parse 失败。
  if (strstr(raw, "Transfer-Encoding: chunked") != NULL ||
      strstr(raw, "transfer-encoding: chunked") != NULL) {
    char *decoded = (char *)malloc((size_t)cap);
    if (!decoded) return -1;
    int dlen = 0;
    char *p = body;
    char *end = body + blen;
    while (p < end) {
      char *crlf = strstr(p, "\r\n");
      if (!crlf || crlf >= end) break;
      long chunk_sz = strtol(p, NULL, 16);
      if (chunk_sz <= 0) break;
      p = crlf + 2;
      if (p + chunk_sz > end) chunk_sz = (long)(end - p);
      int copy_n = (int)chunk_sz;
      if (dlen + copy_n >= cap) copy_n = cap - 1 - dlen;
      if (copy_n > 0) {
        memcpy(decoded + dlen, p, (size_t)copy_n);
        dlen += copy_n;
      }
      p += chunk_sz;
      if (p + 2 <= end && p[0] == '\r' && p[1] == '\n') p += 2;
    }
    decoded[dlen] = 0;
    memcpy(buf, decoded, (size_t)dlen + 1);
    free(decoded);
    return dlen;
  }
  if (blen >= cap) blen = cap - 1;
  memcpy(buf, body, (size_t)blen);
  buf[blen] = 0;
  return blen;
}


#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif
#include <limits.h>
#include <sys/wait.h>

static pid_t g_svc_pid = 0;

MOONBIT_FFI_EXPORT
int32_t moonbit_screen_kacha_sibling_exe(uint8_t *buf, int32_t cap) {
  if (!buf || cap <= 0) return -1;
  char self[PATH_MAX];
#ifdef __APPLE__
  uint32_t sz = sizeof(self);
  if (_NSGetExecutablePath(self, &sz) != 0) return -1;
#else
  ssize_t r = readlink("/proc/self/exe", self, sizeof(self) - 1);
  if (r <= 0) return -1;
  self[r] = '\0';
#endif
  char *slash = strrchr(self, '/');
  if (!slash) return -1;
  *(slash + 1) = '\0';
  int n = snprintf((char *)buf, (size_t)cap, "%sscreen-kacha", self);
  return (n > 0 && n < cap) ? n : -1;
}

MOONBIT_FFI_EXPORT
int32_t moonbit_screen_kacha_spawn_service(const char *exe, int32_t port) {
  if (!exe || !*exe || port <= 0) return -1;
  if (g_svc_pid > 0) {
    int st = 0;
    if (waitpid(g_svc_pid, &st, WNOHANG) == 0) {
      return (int32_t)g_svc_pid;
    }
    g_svc_pid = 0;
  }
  char pbuf[16];
  snprintf(pbuf, sizeof(pbuf), "%d", (int)port);
  pid_t pid = fork();
  if (pid < 0) return -1;
  if (pid == 0) {
    execl(exe, exe, "--port", pbuf, (char *)NULL);
    _exit(127);
  }
  g_svc_pid = pid;
  return (int32_t)pid;
}

MOONBIT_FFI_EXPORT
int32_t moonbit_screen_kacha_stop_service(void) {
  if (g_svc_pid <= 0) return 0;
  int st = 0;
  if (waitpid(g_svc_pid, &st, WNOHANG) == 0) {
    kill(g_svc_pid, SIGTERM);
    for (int i = 0; i < 20; i++) {
      if (waitpid(g_svc_pid, &st, WNOHANG) != 0) {
        g_svc_pid = 0;
        return 0;
      }
      usleep(100000);
    }
    kill(g_svc_pid, SIGKILL);
    waitpid(g_svc_pid, &st, 0);
  }
  g_svc_pid = 0;
  return 0;
}

MOONBIT_FFI_EXPORT
int32_t moonbit_screen_kacha_service_alive(void) {
  if (g_svc_pid <= 0) return 0;
  int st = 0;
  if (waitpid(g_svc_pid, &st, WNOHANG) == 0) return 1;
  g_svc_pid = 0;
  return 0;
}

/* macOS 异步拉起 osascript 弹原生框，不阻塞托盘事件循环。 */
MOONBIT_FFI_EXPORT
void moonbit_screen_kacha_async_dialog(const char *title, const char *body, int32_t is_error) {
#ifdef __APPLE__
  pid_t pid = fork();
  if (pid == 0) {
    setsid();
    pid_t inner = fork();
    if (inner != 0) _exit(0);
    const char *icon = is_error ? "stop" : "note";
    const char *t = title ? title : "";
    const char *b = body ? body : "";
    char script[4096];
    snprintf(script, sizeof(script),
             "on run argv\ndisplay alert (item 1 of argv) message (item 2 of argv) as %s\nend run",
             icon);
    execl("/usr/bin/osascript", "osascript", "-e", script, t, b, (char *)NULL);
    _exit(127);
  }
  if (pid > 0) {
    int st = 0;
    waitpid(pid, &st, 0);
  }
#else
  (void)title; (void)body; (void)is_error;
#endif
}
#endif
