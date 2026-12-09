/*
 * moonimage 的 C 部分：把 BGRA 原始帧缩放并编码成 JPEG / WebP。
 *
 * 只依赖 libjpeg（BSD/IJG）和 libwebp（BSD-3），两者都不传染，
 * 和本项目的 Apache-2.0 兼容。
 *
 * 缩放是自己写的双线性：libswscale 属于 ffmpeg，在部分发行版里是 GPL，
 * 不能碰。这点像素算术没必要为它引入许可证风险。
 */
#include <moonbit.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <errno.h>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <direct.h>
#else
#include <dlfcn.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

#include <jpeglib.h>
#include <png.h>
#include <setjmp.h>
#include <webp/encode.h>

#define MOONIMAGE_MAX_PX ((uint64_t)1 << 28)

static struct {
  int loaded;
  struct jpeg_error_mgr *(*jpeg_std_error)(struct jpeg_error_mgr *);
  void (*jpeg_CreateCompress)(j_compress_ptr, int, size_t);
  void (*jpeg_set_defaults)(j_compress_ptr);
  void (*jpeg_set_quality)(j_compress_ptr, int, boolean);
  void (*jpeg_start_compress)(j_compress_ptr, boolean);
  JDIMENSION (*jpeg_write_scanlines)(j_compress_ptr, JSAMPARRAY, JDIMENSION);
  void (*jpeg_finish_compress)(j_compress_ptr);
  void (*jpeg_destroy_compress)(j_compress_ptr);
  void (*jpeg_CreateDecompress)(j_decompress_ptr, int, size_t);
  boolean (*jpeg_resync_to_restart)(j_decompress_ptr, int);
  int (*jpeg_read_header)(j_decompress_ptr, boolean);
  boolean (*jpeg_start_decompress)(j_decompress_ptr);
  JDIMENSION (*jpeg_read_scanlines)(j_decompress_ptr, JSAMPARRAY, JDIMENSION);
  boolean (*jpeg_finish_decompress)(j_decompress_ptr);
  void (*jpeg_destroy_decompress)(j_decompress_ptr);
  png_structp (*png_create_read_struct)(png_const_charp, png_voidp, png_error_ptr, png_error_ptr);
  png_infop (*png_create_info_struct)(png_const_structrp);
  void (*png_destroy_read_struct)(png_structpp, png_infopp, png_infopp);
  void (*png_set_read_fn)(png_structrp, png_voidp, png_rw_ptr);
  png_voidp (*png_get_io_ptr)(png_const_structrp);
  png_voidp (*png_get_error_ptr)(png_const_structrp);
  void (*png_read_info)(png_structrp, png_infop);
  png_uint_32 (*png_get_IHDR)(png_const_structrp, png_const_infop, png_uint_32 *, png_uint_32 *, int *, int *, int *, int *, int *);
  void (*png_set_strip_16)(png_structrp);
  void (*png_set_expand)(png_structrp);
  void (*png_set_gray_to_rgb)(png_structrp);
  void (*png_set_add_alpha)(png_structrp, png_uint_32, int);
  void (*png_read_update_info)(png_structrp, png_infop);
  size_t (*png_get_rowbytes)(png_const_structrp, png_const_infop);
  void (*png_read_image)(png_structrp, png_bytepp);
  void (*png_read_end)(png_structrp, png_infop);
  size_t (*WebPEncodeRGB)(const uint8_t *, int, int, int, float, uint8_t **);
  void (*WebPFree)(void *);
} img_fn;

static void *img_open_any(const char *const *names) {
  for (int i = 0; names[i] != NULL; i++) {
#ifdef _WIN32
    HMODULE h = LoadLibraryA(names[i]);
    if (h != NULL) return (void *)h;
#else
    void *h = dlopen(names[i], RTLD_LAZY);
    if (h != NULL) return h;
#endif
  }
  return NULL;
}

static void *img_sym(void *h, const char *name) {
#ifdef _WIN32
  return (void *)GetProcAddress((HMODULE)h, name);
#else
  return dlsym(h, name);
#endif
}

static int img_load(void) {
  if (img_fn.loaded > 0) return 0;
  if (img_fn.loaded < 0) return -1;
#ifdef _WIN32
  static const char *const jpeg_names[] = { "jpeg62.dll", "jpeg.dll", "libjpeg.dll", NULL };
  static const char *const png_names[]  = { "libpng16.dll", "libpng.dll", NULL };
  static const char *const webp_names[] = { "libwebp.dll", "webp.dll", NULL };
#elif defined(__APPLE__)
  static const char *const jpeg_names[] = {
    "libjpeg.dylib",
    "/opt/homebrew/opt/jpeg-turbo/lib/libjpeg.dylib",
    "/opt/homebrew/opt/jpeg/lib/libjpeg.dylib",
    "/opt/homebrew/lib/libjpeg.dylib",
    "/usr/local/opt/jpeg-turbo/lib/libjpeg.dylib",
    "/usr/local/opt/jpeg/lib/libjpeg.dylib",
    "/usr/local/lib/libjpeg.dylib",
    NULL
  };
  static const char *const png_names[]  = { "libpng.dylib", "libpng16.dylib", "/opt/homebrew/lib/libpng.dylib", "/usr/local/lib/libpng.dylib", NULL };
  static const char *const webp_names[] = { "libwebp.dylib", "/opt/homebrew/lib/libwebp.dylib", "/usr/local/lib/libwebp.dylib", NULL };
#else
  static const char *const jpeg_names[] = { "libjpeg.so.8", "libjpeg.so.62", "libjpeg.so", NULL };
  static const char *const png_names[]  = { "libpng16.so.16", "libpng16.so", "libpng.so", NULL };
  static const char *const webp_names[] = { "libwebp.so.7", "libwebp.so.6", "libwebp.so", NULL };
#endif
  void *hj = img_open_any(jpeg_names);
  void *hp = img_open_any(png_names);
  void *hw = img_open_any(webp_names);
  if (!hj || !hp || !hw) {
    img_fn.loaded = -1;
    return -1;
  }
#define IMG_SYM(h, field) do { \
  void *p = img_sym((h), #field); \
  if (!p) { img_fn.loaded = -1; return -1; } \
  *(void **)(&img_fn.field) = p; \
} while (0)
  IMG_SYM(hj, jpeg_std_error);
  IMG_SYM(hj, jpeg_CreateCompress);
  IMG_SYM(hj, jpeg_set_defaults);
  IMG_SYM(hj, jpeg_set_quality);
  IMG_SYM(hj, jpeg_start_compress);
  IMG_SYM(hj, jpeg_write_scanlines);
  IMG_SYM(hj, jpeg_finish_compress);
  IMG_SYM(hj, jpeg_destroy_compress);
  IMG_SYM(hj, jpeg_CreateDecompress);
  IMG_SYM(hj, jpeg_resync_to_restart);
  IMG_SYM(hj, jpeg_read_header);
  IMG_SYM(hj, jpeg_start_decompress);
  IMG_SYM(hj, jpeg_read_scanlines);
  IMG_SYM(hj, jpeg_finish_decompress);
  IMG_SYM(hj, jpeg_destroy_decompress);
  IMG_SYM(hp, png_create_read_struct);
  IMG_SYM(hp, png_create_info_struct);
  IMG_SYM(hp, png_destroy_read_struct);
  IMG_SYM(hp, png_set_read_fn);
  IMG_SYM(hp, png_get_io_ptr);
  IMG_SYM(hp, png_get_error_ptr);
  IMG_SYM(hp, png_read_info);
  IMG_SYM(hp, png_get_IHDR);
  IMG_SYM(hp, png_set_strip_16);
  IMG_SYM(hp, png_set_expand);
  IMG_SYM(hp, png_set_gray_to_rgb);
  IMG_SYM(hp, png_set_add_alpha);
  IMG_SYM(hp, png_read_update_info);
  IMG_SYM(hp, png_get_rowbytes);
  IMG_SYM(hp, png_read_image);
  IMG_SYM(hp, png_read_end);
  IMG_SYM(hw, WebPEncodeRGB);
  IMG_SYM(hw, WebPFree);
#undef IMG_SYM
  img_fn.loaded = 1;
  return 0;
}

static FILE *create_private(const char *path) {
  if (path == NULL || *path == '\0') return NULL;
#ifdef _WIN32
  char dir[4096];
  size_t n = strlen(path);
  if (n >= sizeof(dir)) return NULL;
  memcpy(dir, path, n + 1);
  for (size_t i = n; i > 0; i--) {
    if (dir[i - 1] == '/' || dir[i - 1] == '\\') {
      dir[i - 1] = '\0';
      if (dir[0] != '\0') _mkdir(dir);
      break;
    }
  }
  return fopen(path, "wb");
#else
  char dir[4096];
  size_t n = strlen(path);
  if (n >= sizeof(dir)) return NULL;
  memcpy(dir, path, n + 1);
  char *slash = strrchr(dir, '/');
  if (slash != NULL) {
    *slash = '\0';
    if (dir[0] != '\0') {
      if (mkdir(dir, 0700) == 0) {
        chmod(dir, 0700);
      }
    }
  }
  int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0600);
  if (fd < 0) return NULL;
  struct stat st;
  if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode)) {
    fchmod(fd, 0600);
  }
  FILE *f = fdopen(fd, "wb");
  if (f == NULL) {
    close(fd);
    return NULL;
  }
  return f;
#endif
}

/* 读整个文件到堆上。调用方负责 free。失败返回 NULL。 */
static uint8_t *read_file(const char *path, size_t expect) {
  FILE *f = fopen(path, "rb");
  if (f == NULL) return NULL;
  uint8_t *buf = (uint8_t *)malloc(expect);
  if (buf == NULL) {
    fclose(f);
    return NULL;
  }
  size_t got = fread(buf, 1, expect, f);
  fclose(f);
  if (got != expect) {
    free(buf);
    return NULL;
  }
  return buf;
}

/*
 * 一维面积平均的权重表。
 *
 * 把「目标像素 i 由哪些源像素按什么比例合成」预先算好，
 * 后面每个像素只做乘加，不必反复算比例和边界。
 */
typedef struct {
  int *idx;     /* 源下标，长度 = m * max_taps */
  double *w;    /* 权重，同长度 */
  int *count;   /* 每个目标像素用几个源像素 */
  int max_taps;
} box_tab;

static void box_tab_free(box_tab *t) {
  if (t == NULL) return;
  free(t->idx);
  free(t->w);
  free(t->count);
  free(t);
}

/* n 个源像素 → m 个目标像素的权重表。失败返回 NULL。 */
static box_tab *box_tab_build(int n, int m) {
  if (n <= 0 || m <= 0) return NULL;
  box_tab *t = (box_tab *)calloc(1, sizeof(box_tab));
  if (t == NULL) return NULL;
  /* 缩小时一个目标像素最多覆盖 ceil(n/m)+1 个源像素 */
  int taps = (n + m - 1) / m + 1;
  t->max_taps = taps;
  t->idx = (int *)calloc((size_t)m * taps, sizeof(int));
  t->w = (double *)calloc((size_t)m * taps, sizeof(double));
  t->count = (int *)calloc((size_t)m, sizeof(int));
  if (t->idx == NULL || t->w == NULL || t->count == NULL) {
    box_tab_free(t);
    return NULL;
  }
  double ratio = (double)n / (double)m;
  for (int i = 0; i < m; i++) {
    double start = i * ratio;
    double end = (i + 1) * ratio;
    int s0 = (int)start;
    int s1 = (int)(end + 0.9999);
    if (s1 > n) s1 = n;
    if (s0 >= n) s0 = n - 1;
    int k = 0;
    for (int sx = s0; sx < s1 && k < taps; sx++) {
      double a = start > sx ? start : sx;
      double b = end < sx + 1 ? end : sx + 1;
      double w = b - a;
      if (w <= 0) continue;
      t->idx[i * taps + k] = sx;
      t->w[i * taps + k] = w;
      k++;
    }
    t->count[i] = k;
  }
  return t;
}

/*
 * BGRA → RGB，顺带缩放。
 *
 * 缩小用分离式面积平均（先横后竖），放大用双线性。
 * 输出前把 BGRA 换成 RGB，JPEG 要的是 RGB 顺序。
 *
 * 竖 pass 按行累加而不是按列：一列一列读会让 CPU 缓存完全失效，
 * 实测慢三倍。这里先把一整个目标行累加到 int32 缓冲，再统一除权重。
 *
 * 返回 0 成功，-1 失败（这七处 return 全是分配失败）。失败时已经把自己
 * 分配出去的内存全部释放，dst 的内容是未定义的 —— 调用方必须当失败处理。
 * 这条返回值是后加的：原来它返回 void，内存吃紧时中间那几块缓冲分配失败、
 * 直接 return，调用方照样拿没写完的 dst 去编码，产出一张纯灰的 JPEG 还报
 * 成功。实测只让「1920*90*4」那一块分配失败，就能稳定复现整张 (90,90,90)。
 */
static int bgra_to_rgb_scaled(const uint8_t *src, int sw, int sh, uint8_t *dst,
                              int dw, int dh) {
  const uint8_t *base = src;
  uint8_t *owned = NULL;

  if (dw != sw || dh != sh) {
    /* 中间结果：先竖向缩到 dh 行，宽度仍是 sw */
    uint8_t *mid = NULL;
    if (dh != sh) {
      mid = (uint8_t *)malloc((size_t)sw * dh * 4);
      if (mid == NULL) return -1;
      box_tab *vt = box_tab_build(sh, dh);
      if (vt == NULL) { free(mid); return -1; }
      int32_t *acc = (int32_t *)malloc((size_t)sw * 4 * sizeof(int32_t));
      if (acc == NULL) { free(mid); box_tab_free(vt); return -1; }
      for (int y = 0; y < dh; y++) {
        size_t n4 = (size_t)sw * 4;
        memset(acc, 0, n4 * sizeof(int32_t));
        double wsum = 0;
        for (int k = 0; k < vt->count[y]; k++) {
          int sy = vt->idx[y * vt->max_taps + k];
          double w = vt->w[y * vt->max_taps + k];
          /* 权重放大成整数参与累加，避免浮点累加的开销 */
          int32_t iw = (int32_t)(w * 1024.0 + 0.5);
          const uint8_t *row = src + (size_t)sy * sw * 4;
          for (size_t i = 0; i < n4; i++) acc[i] += row[i] * iw;
          wsum += w;
        }
        /* 除法很贵（每像素一次会吃掉几十毫秒），改成乘倒数 */
        double inv = wsum > 0 ? 1.0 / (wsum * 1024.0) : 0.0;
        uint8_t *orow = mid + (size_t)y * sw * 4;
        for (size_t i = 0; i < n4; i++) {
          int v = (int)(acc[i] * inv + 0.5);
          orow[i] = (uint8_t)(v < 0 ? 0 : (v > 255 ? 255 : v));
        }
      }
      free(acc);
      box_tab_free(vt);
    }

    const uint8_t *hsrc = mid != NULL ? mid : src;
    int hh = mid != NULL ? dh : sh;

    if (dw != sw) {
      uint8_t *out = (uint8_t *)malloc((size_t)dw * hh * 4);
      if (out == NULL) { free(mid); return -1; }
      box_tab *ht = box_tab_build(sw, dw);
      if (ht == NULL) { free(mid); free(out); return -1; }
      /* 权重一次性转成定点整数，内层循环就不用碰浮点了 */
      int32_t *iw_tab = (int32_t *)malloc((size_t)dw * ht->max_taps * sizeof(int32_t));
      int32_t *iw_sum = (int32_t *)malloc((size_t)dw * sizeof(int32_t));
      double *iw_inv = (double *)malloc((size_t)dw * sizeof(double));
      if (iw_tab == NULL || iw_sum == NULL || iw_inv == NULL) {
        free(iw_tab); free(iw_sum); free(iw_inv);
        box_tab_free(ht); free(mid); free(out); return -1;
      }
      for (int x = 0; x < dw; x++) {
        int32_t sum = 0;
        for (int k = 0; k < ht->count[x]; k++) {
          int32_t iw = (int32_t)(ht->w[x * ht->max_taps + k] * 1024.0 + 0.5);
          iw_tab[x * ht->max_taps + k] = iw;
          sum += iw;
        }
        iw_sum[x] = sum > 0 ? sum : 1;
        iw_inv[x] = sum > 0 ? 1.0 / (double)sum : 0.0;
      }
      for (int y = 0; y < hh; y++) {
        const uint8_t *srow = hsrc + (size_t)y * sw * 4;
        uint8_t *orow = out + (size_t)y * dw * 4;
        for (int x = 0; x < dw; x++) {
          int32_t r = 0, g = 0, b = 0, a = 0;
          int nk = ht->count[x];
          const int *ix = ht->idx + x * ht->max_taps;
          const int32_t *iw = iw_tab + x * ht->max_taps;
          for (int k = 0; k < nk; k++) {
            const uint8_t *p = srow + (size_t)ix[k] * 4;
            int32_t w = iw[k];
            b += p[0] * w;
            g += p[1] * w;
            r += p[2] * w;
            a += p[3] * w;
          }
          double inv = iw_inv[x];
          uint8_t *o = orow + (size_t)x * 4;
          o[0] = (uint8_t)(b * inv + 0.5);
          o[1] = (uint8_t)(g * inv + 0.5);
          o[2] = (uint8_t)(r * inv + 0.5);
          o[3] = (uint8_t)(a * inv + 0.5);
        }
      }
      free(iw_tab);
      free(iw_sum);
      free(iw_inv);
      box_tab_free(ht);
      free(mid);
      owned = out;
      base = out;
    } else {
      owned = mid;
      base = hsrc;
    }
  }

  /* BGRA → RGB */
  int n = dw * dh;
  for (int i = 0; i < n; i++) {
    dst[i * 3 + 0] = base[i * 4 + 2];
    dst[i * 3 + 1] = base[i * 4 + 1];
    dst[i * 3 + 2] = base[i * 4 + 0];
  }
  free(owned);
  return 0;
}

/*
 * BGRA 内存缓冲 → JPEG 或 WebP 文件。缩放也在里面做。
 *
 * 原来的两个导出函数各自写了一遍「算高度、缩放、编码」，加光标合成时
 * 会有第三份。抽出来一份，谁要编码都走这里。
 *
 *   bgra    输入像素，宽*高*4
 *   dst_w   目标宽度；<=0 或 >= w 表示不缩放
 *   webp    0 编 JPEG，1 编 WebP
 *
 * 返回 0 成功，非 0 失败。
 */
/* libjpeg 默认的 error_exit 会直接 exit(EXIT_FAILURE)。
 *
 * 解码方向：服务读到一张坏图就被拖死。
 * 编码方向：写盘失败（磁盘满、配额打满）同样会把整个服务带走，而不是让
 * 这一次请求返回 500。
 * 两边都换成 longjmp 跳回来，按失败返回。 */
typedef struct {
  struct jpeg_error_mgr pub;
  jmp_buf jb;
} jpeg_jmp;

static void jpeg_fail(j_common_ptr cinfo) {
  jpeg_jmp *e = (jpeg_jmp *)cinfo->err;
  longjmp(e->jb, 1);
}

static void jpeg_quiet(j_common_ptr cinfo) { (void)cinfo; }

/* ---- 跨 CRT 的 FILE* I/O 回调 --------------------------------------------
 * Windows 下主程序编译用 /MT（静态 CRT），vcpkg 的 libjpeg/libpng DLL 用 /MD
 * （ucrtbase.dll），两者 FILE* 结构不能混用。改用自定义 destination/source/read
 * 回调，在主程序这一侧做 fread/fwrite，DLL 侧完全不碰 FILE*。
 */
#define IMG_IO_BUF_SIZE 16384

typedef struct {
  struct jpeg_destination_mgr pub;
  FILE *fp;
  JOCTET buf[IMG_IO_BUF_SIZE];
  int write_failed;
} img_jpeg_dest;

static void img_jpeg_init_dest(j_compress_ptr cinfo) {
  img_jpeg_dest *d = (img_jpeg_dest *)cinfo->dest;
  d->pub.next_output_byte = d->buf;
  d->pub.free_in_buffer = IMG_IO_BUF_SIZE;
}

static boolean img_jpeg_empty_output(j_compress_ptr cinfo) {
  img_jpeg_dest *d = (img_jpeg_dest *)cinfo->dest;
  if (fwrite(d->buf, 1, IMG_IO_BUF_SIZE, d->fp) != IMG_IO_BUF_SIZE) {
    d->write_failed = 1;
    jpeg_fail((j_common_ptr)cinfo);
  }
  d->pub.next_output_byte = d->buf;
  d->pub.free_in_buffer = IMG_IO_BUF_SIZE;
  return TRUE;
}

static void img_jpeg_term_dest(j_compress_ptr cinfo) {
  img_jpeg_dest *d = (img_jpeg_dest *)cinfo->dest;
  size_t left = IMG_IO_BUF_SIZE - d->pub.free_in_buffer;
  if (left > 0) {
    if (fwrite(d->buf, 1, left, d->fp) != left) {
      d->write_failed = 1;
      jpeg_fail((j_common_ptr)cinfo);
    }
  }
  if (fflush(d->fp) != 0) {
    d->write_failed = 1;
    jpeg_fail((j_common_ptr)cinfo);
  }
}

static void img_jpeg_setup_dest(j_compress_ptr cinfo, img_jpeg_dest *d, FILE *fp) {
  d->fp = fp;
  d->write_failed = 0;
  d->pub.init_destination = img_jpeg_init_dest;
  d->pub.empty_output_buffer = img_jpeg_empty_output;
  d->pub.term_destination = img_jpeg_term_dest;
  d->pub.next_output_byte = d->buf;
  d->pub.free_in_buffer = IMG_IO_BUF_SIZE;
  cinfo->dest = &d->pub;
}

typedef struct {
  struct jpeg_source_mgr pub;
  FILE *fp;
  JOCTET buf[IMG_IO_BUF_SIZE];
  JOCTET eoi[2];
} img_jpeg_src;

static void img_jpeg_init_src(j_decompress_ptr cinfo) {
  img_jpeg_src *s = (img_jpeg_src *)cinfo->src;
  s->pub.bytes_in_buffer = 0;
  s->pub.next_input_byte = s->buf;
}

static boolean img_jpeg_fill_input(j_decompress_ptr cinfo) {
  img_jpeg_src *s = (img_jpeg_src *)cinfo->src;
  size_t n = fread(s->buf, 1, IMG_IO_BUF_SIZE, s->fp);
  if (n == 0) {
    s->eoi[0] = (JOCTET)0xFF;
    s->eoi[1] = (JOCTET)JPEG_EOI;
    s->pub.next_input_byte = s->eoi;
    s->pub.bytes_in_buffer = 2;
  } else {
    s->pub.next_input_byte = s->buf;
    s->pub.bytes_in_buffer = n;
  }
  return TRUE;
}

static void img_jpeg_skip_input(j_decompress_ptr cinfo, long num_bytes) {
  img_jpeg_src *s = (img_jpeg_src *)cinfo->src;
  if (num_bytes <= 0) return;
  while (num_bytes > (long)s->pub.bytes_in_buffer) {
    num_bytes -= (long)s->pub.bytes_in_buffer;
    img_jpeg_fill_input(cinfo);
  }
  s->pub.next_input_byte += (size_t)num_bytes;
  s->pub.bytes_in_buffer -= (size_t)num_bytes;
}

static void img_jpeg_term_src(j_decompress_ptr cinfo) { (void)cinfo; }

static void img_jpeg_setup_src(j_decompress_ptr cinfo, img_jpeg_src *s, FILE *fp) {
  s->fp = fp;
  s->pub.init_source = img_jpeg_init_src;
  s->pub.fill_input_buffer = img_jpeg_fill_input;
  s->pub.skip_input_data = img_jpeg_skip_input;
  s->pub.resync_to_restart = img_fn.jpeg_resync_to_restart;
  s->pub.term_source = img_jpeg_term_src;
  s->pub.bytes_in_buffer = 0;
  s->pub.next_input_byte = NULL;
  cinfo->src = &s->pub;
}

static void img_png_read_cb(png_structp png_ptr, png_bytep data, size_t length) {
  FILE *fp = (FILE *)img_fn.png_get_io_ptr(png_ptr);
  if (fp == NULL || fread(data, 1, length, fp) != length) {
    jmp_buf *jb = (jmp_buf *)img_fn.png_get_error_ptr(png_ptr);
    if (jb != NULL) longjmp(*jb, 1);
  }
}

static void img_png_err_cb(png_structp png_ptr, png_const_charp msg) {
  (void)msg;
  jmp_buf *jb = (jmp_buf *)img_fn.png_get_error_ptr(png_ptr);
  if (jb != NULL) longjmp(*jb, 1);
}

static void img_png_warn_cb(png_structp png_ptr, png_const_charp msg) {
  (void)png_ptr;
  (void)msg;
}

static int encode_bgra(const uint8_t *bgra, int w, int h, int dst_w,
                       int quality, int webp, const char *out_path) {
  if (img_load() != 0) return 7;
  if (w <= 0 || h <= 0 || quality < 1 || quality > 100) return 1;

  int dw = (dst_w <= 0 || dst_w > w) ? w : dst_w;
  /* 高度按比例算，四舍五入而不是截断：
   * 截断会让 40x30 → 13 宽算出 9 高（应为 9.75），画面轻微压扁。
   * 至少给 1 行，否则 37x23 → 1 宽会算出 0 高，整个渲染直接失败。 */
  int dh = (int)(((int64_t)h * dw + w / 2) / w);
  if (dh < 1) dh = 1;

  uint8_t *rgb = (uint8_t *)malloc((size_t)dw * dh * 3);
  if (rgb == NULL) return 3;
  /* 缩放自己也有几块临时缓冲要分配。它失败时 dst 里是没有意义的旧堆内容，
   * 绝不能接着编 —— 那样会产出一张「成功」的纯色图。归到和 rgb 分配失败
   * 同一个错误码：都是「内存不够，这一帧编不出来」。 */
  if (bgra_to_rgb_scaled(bgra, w, h, rgb, dw, dh) != 0) {
    free(rgb);
    return 3;
  }

  if (webp) {
    uint8_t *out = NULL;
    size_t out_len = img_fn.WebPEncodeRGB(rgb, dw, dh, dw * 3, (float)quality, &out);
    free(rgb);
    if (out_len == 0 || out == NULL) return 5;
    FILE *fp = create_private(out_path);
    if (fp == NULL) {
      img_fn.WebPFree(out);
      return 4;
    }
    size_t written = fwrite(out, 1, out_len, fp);
    fclose(fp);
    img_fn.WebPFree(out);
    return written == out_len ? 0 : 6;
  }

  struct jpeg_compress_struct cinfo;
  jpeg_jmp jerr;
  cinfo.err = img_fn.jpeg_std_error(&jerr.pub);
  /* 编码这一侧同样不能用默认的 error_exit。
   *
   * 写盘失败（磁盘满、/dev/full、配额打满）时 libjpeg 会调 error_exit，
   * 默认实现直接 exit(EXIT_FAILURE)：一次写失败就把整个服务带走，
   * 而不是让这次请求返回 500。 */
  jerr.pub.error_exit = jpeg_fail;
  jerr.pub.output_message = jpeg_quiet;
  /* setjmp 之后才赋值的自动变量必须是 volatile，否则 error_exit 长跳回来时
   * 读到的值不确定（编译器可以只把它们放在寄存器里）。
   *
   * created 决定要不要 destroy：jpeg_create_compress 自己 OOM 时它还是 0，
   * 这时候对没初始化过的 cinfo 调 jpeg_destroy_compress 就是拿垃圾指针去
   * free —— 内存本来就不够，再崩一次，比静默失败更难查。 */
  FILE *volatile fp = NULL;
  volatile int created = 0;
  int failed = 0;
  img_jpeg_dest jdest;
  if (setjmp(jerr.jb)) {
    failed = 1;
  } else {
    img_fn.jpeg_CreateCompress(&cinfo, JPEG_LIB_VERSION, (size_t)sizeof(struct jpeg_compress_struct));
    created = 1;
    fp = create_private(out_path);
    if (fp == NULL) {
      img_fn.jpeg_destroy_compress(&cinfo);
      free(rgb);
      return 4;
    }
    img_jpeg_setup_dest(&cinfo, &jdest, fp);
    cinfo.image_width = (JDIMENSION)dw;
    cinfo.image_height = (JDIMENSION)dh;
    cinfo.input_components = 3;
    cinfo.in_color_space = JCS_RGB;
    img_fn.jpeg_set_defaults(&cinfo);
    img_fn.jpeg_set_quality(&cinfo, quality, TRUE);
    /* 打开 Huffman 优化：体积能小 5% 左右，代价是编码稍慢 */
    cinfo.optimize_coding = TRUE;
    img_fn.jpeg_start_compress(&cinfo, TRUE);

    while (cinfo.next_scanline < cinfo.image_height) {
      JSAMPROW row = rgb + (size_t)cinfo.next_scanline * dw * 3;
      img_fn.jpeg_write_scanlines(&cinfo, &row, 1);
    }

    img_fn.jpeg_finish_compress(&cinfo);
  }
  if (fp != NULL) fclose(fp);
  if (created) img_fn.jpeg_destroy_compress(&cinfo);
  free(rgb);
  return failed ? 7 : 0;
}

/*
 * BGRA 文件 → JPEG 文件。
 *
 *   bgra_path  输入：原始帧，宽*高*4 字节
 *   w, h       输入尺寸
 *   dst_w      目标宽度；<=0 或 >= w 表示不缩放
 *   quality    JPEG 质量 1-100
 *   out_path   输出文件
 *
 * 返回 0 成功，非 0 失败（调用方只看非零）。
 */
int32_t moonbit_image_bgra_to_jpeg(const char *bgra_path, int32_t w, int32_t h,
                                   int32_t dst_w, int32_t quality,
                                   const char *out_path) {
  if (w <= 0 || h <= 0) return 1;
  size_t need = (size_t)w * h * 4;
  uint8_t *bgra = read_file(bgra_path, need);
  if (bgra == NULL) return 2;
  int rc = encode_bgra(bgra, w, h, dst_w, quality, 0, out_path);
  free(bgra);
  return rc;
}

/*
 * BGRA 文件 → WebP 文件。参数含义同上。
 *
 * WebP 有损压缩比 JPEG 慢一些，但体积能小两三成。
 */
int32_t moonbit_image_bgra_to_webp(const char *bgra_path, int32_t w, int32_t h,
                                   int32_t dst_w, int32_t quality,
                                   const char *out_path) {
  if (w <= 0 || h <= 0) return 1;
  size_t need = (size_t)w * h * 4;
  uint8_t *bgra = read_file(bgra_path, need);
  if (bgra == NULL) return 2;
  int rc = encode_bgra(bgra, w, h, dst_w, quality, 1, out_path);
  free(bgra);
  return rc;
}

/* ==================================================================
 * 光标合成，以及「文件 → 缩放 → 编码」这一条
 *
 * 这两块原来都走 ImageMagick 命令行。贴图用 over，负片用「裁剪 + 反色 +
 * CopyOpacity 再用 over 贴回去」，加起来不到一百行，自己做掉就不依赖
 * 外部程序了。像素语义严格照 magick 那版对齐。
 * ================================================================== */

/* JPEG 文件 → BGRA。返回 malloc 的缓冲；失败返回 NULL。 */
static uint8_t *decode_jpeg_bgra(const char *path, int *out_w, int *out_h) {
  if (img_load() != 0) return NULL;
  FILE *fp = fopen(path, "rb");
  if (fp == NULL) return NULL;

  struct jpeg_decompress_struct cinfo;
  jpeg_jmp jerr;
  /* 必须是 volatile。
   *
   * C 标准规定 setjmp 之后才赋值的非 volatile 自动变量，longjmp 回来后的值
   * 是不确定的：编译器可以只把它们放在寄存器里，跳回来就读到旧值或垃圾。
   * 清理路径拿它们 free，轻则漏 free（畸形图每次几 MB），重则 free 野指针。 */
  uint8_t * volatile bgra = NULL;
  uint8_t * volatile row = NULL;
  /* 跟 jpeg_header_dims 一样：create 之前 error_exit 也可能跳回来
   * （比如分配内存失败），那时 cinfo 还是没初始化的栈内容，不能 destroy。 */
  volatile int created = 0;

  cinfo.err = img_fn.jpeg_std_error(&jerr.pub);
  jerr.pub.error_exit = jpeg_fail;
  jerr.pub.output_message = jpeg_quiet;

  if (setjmp(jerr.jb)) {
    if (created) img_fn.jpeg_destroy_decompress(&cinfo);
    free(bgra);
    free(row);
    fclose(fp);
    return NULL;
  }

  img_jpeg_src jsrc;
  img_fn.jpeg_CreateDecompress(&cinfo, JPEG_LIB_VERSION, (size_t)sizeof(struct jpeg_decompress_struct));
  created = 1;
  img_jpeg_setup_src(&cinfo, &jsrc, fp);
  img_fn.jpeg_read_header(&cinfo, TRUE);
  cinfo.out_color_space = JCS_RGB;
  img_fn.jpeg_start_decompress(&cinfo);

  int w = (int)cinfo.output_width;
  int h = (int)cinfo.output_height;
  if (w <= 0 || h <= 0) {
    img_fn.jpeg_destroy_decompress(&cinfo);
    fclose(fp);
    return NULL;
  }

  bgra = (uint8_t *)malloc((size_t)w * h * 4);
  row = (uint8_t *)malloc((size_t)w * 3);
  if (bgra == NULL || row == NULL) {
    img_fn.jpeg_destroy_decompress(&cinfo);
    free(bgra);
    free(row);
    fclose(fp);
    return NULL;
  }

  while (cinfo.output_scanline < cinfo.image_height) {
    int y = (int)cinfo.output_scanline;
    JSAMPROW r = row;
    img_fn.jpeg_read_scanlines(&cinfo, &r, 1);
    uint8_t *d = bgra + (size_t)y * w * 4;
    for (int x = 0; x < w; x++) {
      d[x * 4 + 0] = row[x * 3 + 2]; /* B */
      d[x * 4 + 1] = row[x * 3 + 1]; /* G */
      d[x * 4 + 2] = row[x * 3 + 0]; /* R */
      d[x * 4 + 3] = 255;
    }
  }

  img_fn.jpeg_finish_decompress(&cinfo);
  img_fn.jpeg_destroy_decompress(&cinfo);
  fclose(fp);
  free(row);
  *out_w = w;
  *out_h = h;
  return bgra;
}

/* PNG 文件 → RGBA，灰度图和灰度+alpha 都统一展开成 RGBA。
 *
 * 这里用完整接口而不是 `png_image_*` 简化接口：简化接口读出来会做 gamma
 * 转换，实测 128 变成 186，整张图亮一档，而且 PNG_IMAGE_FLAG_COLORSPACE_NOT_sRGB
 * 也关不掉。完整接口只要不调用 png_set_gamma，值就和文件里写的一致。
 */
static uint8_t *decode_png_rgba(const char *path, int *out_w, int *out_h) {
  if (img_load() != 0) return NULL;
  FILE *fp = fopen(path, "rb");
  if (fp == NULL) return NULL;

  jmp_buf png_jb;
  png_structp png = img_fn.png_create_read_struct(PNG_LIBPNG_VER_STRING, &png_jb,
                                                  img_png_err_cb, img_png_warn_cb);
  if (png == NULL) {
    fclose(fp);
    return NULL;
  }
  png_infop info = img_fn.png_create_info_struct(png);
  if (info == NULL) {
    img_fn.png_destroy_read_struct(&png, NULL, NULL);
    fclose(fp);
    return NULL;
  }

  /* 同 decode_jpeg_bgra：setjmp 之后赋值的自动变量必须 volatile，
   * 否则 longjmp 回来拿去 free 的是不确定值。 */
  uint8_t * volatile buf = NULL;
  png_bytep * volatile rows = NULL;
  if (setjmp(png_jb)) {
    img_fn.png_destroy_read_struct(&png, &info, NULL);
    fclose(fp);
    free(buf);
    free(rows);
    return NULL;
  }

  img_fn.png_set_read_fn(png, fp, img_png_read_cb);
  img_fn.png_read_info(png, info);

  png_uint_32 w = 0;
  png_uint_32 h = 0;
  int depth = 0;
  int ctype = 0;
  img_fn.png_get_IHDR(png, info, &w, &h, &depth, &ctype, NULL, NULL, NULL);

  /* 尺寸先过闸再往下走。
   *
   * w、h 全部来自文件头：一个 60000×60000 的 PNG 几十字节就能构造出来，
   * 展开成 RGBA 是 14.4 GB。这里不能指望后面的 malloc 兜底 —— Linux 的
   * overcommit 会让 malloc 当场返回成功，真正的物理页是在 png_read_image
   * 逐行写进去时才摸到的，结果不是「这次调用失败」，而是整台机器被拖进
   * 换页，服务一起僵住。所以判据放在分配之前，按像素数写。 */
  if (w == 0 || h == 0 || (uint64_t)w * (uint64_t)h > MOONIMAGE_MAX_PX) {
    img_fn.png_destroy_read_struct(&png, &info, NULL);
    fclose(fp);
    return NULL;
  }

  /* 统一成 8 位 RGBA：调色板展开、低位深补齐、灰度转 RGB、没有 alpha 就补一个 */
  img_fn.png_set_expand(png);
  img_fn.png_set_strip_16(png);
  img_fn.png_set_gray_to_rgb(png);
  img_fn.png_set_add_alpha(png, 0xFF, PNG_FILLER_AFTER);
  img_fn.png_read_update_info(png, info);

  size_t rowbytes = img_fn.png_get_rowbytes(png, info);
  buf = (uint8_t *)malloc(rowbytes * h);
  rows = (png_bytep *)malloc(sizeof(png_bytep) * h);
  if (buf == NULL || rows == NULL) {
    img_fn.png_destroy_read_struct(&png, &info, NULL);
    fclose(fp);
    free(buf);
    free(rows);
    return NULL;
  }
  for (png_uint_32 y = 0; y < h; y++) {
    rows[y] = buf + (size_t)y * rowbytes;
  }
  img_fn.png_read_image(png, rows);
  img_fn.png_read_end(png, NULL);
  img_fn.png_destroy_read_struct(&png, &info, NULL);
  fclose(fp);
  free(rows);

  *out_w = (int)w;
  *out_h = (int)h;
  return buf;
}

/* 帧文件 → BGRA。正常路径这里永远是 JPEG（自己编的），但假帧源
 * 直接把测试图的原始字节塞给 shot，可能是 PNG。看文件头认一下，
 * 免得测试和演示时悄悄画不出光标。 */
static uint8_t *decode_frame_bgra(const char *path, int *w, int *h) {
  FILE *fp = fopen(path, "rb");
  if (fp == NULL) return NULL;
  unsigned char head[8];
  size_t n = fread(head, 1, 8, fp);
  fclose(fp);
  int is_png = n >= 8 && head[0] == 0x89 && head[1] == 'P' && head[2] == 'N' &&
               head[3] == 'G';
  if (!is_png) return decode_jpeg_bgra(path, w, h);

  int pw = 0;
  int ph = 0;
  uint8_t *rgba = decode_png_rgba(path, &pw, &ph);
  if (rgba == NULL) return NULL;
  uint8_t *bgra = (uint8_t *)malloc((size_t)pw * ph * 4);
  if (bgra == NULL) {
    free(rgba);
    return NULL;
  }
  /* decode_png_rgba 已经按像素数封顶（≤ MOONIMAGE_MAX_PX），这里再按 size_t
   * 算一遍：上限哪天调大，`int pw * ph` 会先溢出成负数、循环变成一次都不跑，
   * 症状是「图是全黑的」而不是「分配失败」，很难往这里想。 */
  size_t n_px = (size_t)pw * (size_t)ph;
  for (size_t i = 0; i < n_px; i++) {
    bgra[i * 4 + 0] = rgba[i * 4 + 2];
    bgra[i * 4 + 1] = rgba[i * 4 + 1];
    bgra[i * 4 + 2] = rgba[i * 4 + 0];
    bgra[i * 4 + 3] = 255;
  }
  free(rgba);
  *w = pw;
  *h = ph;
  return bgra;
}

/* 半透明箭头贴在帧上。等价于 magick 的 -compose over -composite。
 * 帧本身不透明，alpha 通道不用管。 */
static void composite_soft(uint8_t *dst, int dw, int dh,
                           const uint8_t *arrow, int aw, int ah, int x, int y) {
  for (int j = 0; j < ah; j++) {
    int dy = y + j;
    if (dy < 0 || dy >= dh) continue;
    const uint8_t *srow = arrow + (size_t)j * aw * 4;
    uint8_t *drow = dst + (size_t)dy * dw * 4;
    for (int i = 0; i < aw; i++) {
      int dx = x + i;
      if (dx < 0 || dx >= dw) continue;
      const uint8_t *s = srow + (size_t)i * 4; /* RGBA */
      int a = s[3];
      if (a == 0) continue;
      uint8_t *d = drow + (size_t)dx * 4; /* BGRA */
      int ia = 255 - a;
      d[0] = (uint8_t)((s[2] * a + d[0] * ia + 127) / 255);
      d[1] = (uint8_t)((s[1] * a + d[1] * ia + 127) / 255);
      d[2] = (uint8_t)((s[0] * a + d[2] * ia + 127) / 255);
    }
  }
}

/* 负片：把蒙版当 alpha，混合「反色后的原像素」和原像素。
 *
 * magick 那版是「裁剪 + -negate + CopyOpacity + over」，等价于
 * dst = 反色后 * a + 原像素 * (1 - a)，a 取蒙版的灰度值。
 * 蒙版是灰度 PNG，展开成 RGBA 后灰度在 r 通道。 */
static void composite_neg(uint8_t *dst, int dw, int dh,
                          const uint8_t *mask, int mw, int mh, int x, int y) {
  for (int j = 0; j < mh; j++) {
    int dy = y + j;
    if (dy < 0 || dy >= dh) continue;
    const uint8_t *srow = mask + (size_t)j * mw * 4;
    uint8_t *drow = dst + (size_t)dy * dw * 4;
    for (int i = 0; i < mw; i++) {
      int dx = x + i;
      if (dx < 0 || dx >= dw) continue;
      int a = srow[(size_t)i * 4 + 0];
      if (a == 0) continue;
      uint8_t *d = drow + (size_t)dx * 4;
      int ia = 255 - a;
      d[0] = (uint8_t)(((255 - d[0]) * a + d[0] * ia + 127) / 255);
      d[1] = (uint8_t)(((255 - d[1]) * a + d[1] * ia + 127) / 255);
      d[2] = (uint8_t)(((255 - d[2]) * a + d[2] * ia + 127) / 255);
    }
  }
}

/*
 * 帧 → 画光标 → 缩放 → 编码。取代原来那条 magick 命令。
 *
 *   src_path      源：BGRA 原始帧，或已经抓好的 JPEG
 *   src_is_bgra   1 表示 src 是 BGRA 文件，用 src_w/src_h；0 表示 JPEG
 *   overlay_png   半透明模式传箭头素材，负片传空串
 *   mask_png      负片模式传蒙版，半透明传空串
 *
 * 注意「没传」是用空串表示而不是 NULL：MoonBit 那边不好表达空指针，
 * 一律转成 C 字符串，空串转出来就是一个指向 \0 的合法指针。
 *   x, y          光标位置，可以超出画面，越界的部分会被裁掉
 *   dst_w         目标宽度，<=0 表示不缩放
 *   webp          0 编 JPEG，1 编 WebP
 *
 * 返回 0 成功，非 0 失败。
 */
int32_t moonbit_image_cursor(const char *src_path, int32_t src_is_bgra,
                             int32_t src_w, int32_t src_h,
                             const char *overlay_png, const char *mask_png,
                             int32_t x, int32_t y, int32_t dst_w,
                             int32_t quality, int32_t webp,
                             const char *out_path) {
  int w = 0;
  int h = 0;
  uint8_t *frame = NULL;

  if (src_is_bgra) {
    w = (int)src_w;
    h = (int)src_h;
    if (w <= 0 || h <= 0) return 1;
    frame = read_file(src_path, (size_t)w * h * 4);
  } else {
    frame = decode_frame_bgra(src_path, &w, &h);
  }
  if (frame == NULL) return 2;

  if (overlay_png != NULL && overlay_png[0] != '\0') {
    int aw = 0;
    int ah = 0;
    uint8_t *ov = decode_png_rgba(overlay_png, &aw, &ah);
    if (ov == NULL) {
      free(frame);
      return 7;
    }
    composite_soft(frame, w, h, ov, aw, ah, (int)x, (int)y);
    free(ov);
  }

  if (mask_png != NULL && mask_png[0] != '\0') {
    int mw = 0;
    int mh = 0;
    uint8_t *mk = decode_png_rgba(mask_png, &mw, &mh);
    if (mk == NULL) {
      free(frame);
      return 7;
    }
    composite_neg(frame, w, h, mk, mw, mh, (int)x, (int)y);
    free(mk);
  }

  int rc = encode_bgra(frame, w, h, (int)dst_w, (int)quality, (int)webp,
                       out_path);
  free(frame);
  return rc;
}

/*
 * JPEG 文件 → 缩放 → JPEG 或 WebP 文件。取代 magick 那条纯缩放路径。
 *
 * 走 PipeWire 时用不到它：那条路直接从原始 BGRA 重编码。只有退回
 * spectacle 或假帧源、手上只有 JPEG 时才需要先解码。
 */
int32_t moonbit_image_jpeg_to_file(const char *src_path, int32_t dst_w,
                                   int32_t quality, int32_t webp,
                                   const char *out_path) {
  int w = 0;
  int h = 0;
  uint8_t *frame = decode_frame_bgra(src_path, &w, &h);
  if (frame == NULL) return 2;
  int rc = encode_bgra(frame, w, h, (int)dst_w, (int)quality, (int)webp,
                       out_path);
  free(frame);
  return rc;
}

/* ---- 归一化矩形裁剪 ------------------------------------------------------ */

static int jpeg_header_dims(const char *path, int *out_w, int *out_h) {
  if (img_load() != 0) return 1;
  struct jpeg_decompress_struct cinfo;
  jpeg_jmp jerr;
  /* setjmp 之后被改动的自动变量要是 volatile，否则长跳回来时值可能是旧的 */
  volatile int created = 0;
  jerr.pub.error_exit = jpeg_fail;
  jerr.pub.output_message = jpeg_quiet;
  cinfo.err = img_fn.jpeg_std_error(&jerr.pub);
  jerr.pub.error_exit = jpeg_fail;
  jerr.pub.output_message = jpeg_quiet;
  FILE *volatile fp = NULL;
  if (setjmp(jerr.jb)) {
    /* 只有真正 create 过才 destroy：对未初始化的结构体做析构会直接段错误 */
    if (created) img_fn.jpeg_destroy_decompress(&cinfo);
    if (fp != NULL) fclose(fp);
    return 1;
  }
  fp = fopen(path, "rb");
  if (fp == NULL) return 1;
  img_jpeg_src jsrc;
  img_fn.jpeg_CreateDecompress(&cinfo, JPEG_LIB_VERSION, (size_t)sizeof(struct jpeg_decompress_struct));
  created = 1;
  img_jpeg_setup_src(&cinfo, &jsrc, fp);
  img_fn.jpeg_read_header(&cinfo, TRUE);
  *out_w = (int)cinfo.image_width;
  *out_h = (int)cinfo.image_height;
  img_fn.jpeg_destroy_decompress(&cinfo);
  fclose(fp);
  return 0;
}

/* 图片尺寸：(w << 32) | h；失败返回 -1。
 *
 * 只读 JPEG 头，不做完整解码 —— /health 会被频繁调用，为了报两个数字去解
 * 一张 1920x1080 的图不划算。PNG（只在假帧源下出现）退化成完整解码。 */
long long moonbit_image_dims(const char *path) {
  int w = 0;
  int h = 0;
  if (jpeg_header_dims(path, &w, &h) != 0) {
    uint8_t *px = decode_frame_bgra(path, &w, &h);
    if (px == NULL) return -1;
    free(px);
  }
  if (w <= 0 || h <= 0) return -1;
  return ((long long)w << 32) | (unsigned int)h;
}

/* 归一化矩形（0..1）→ 裁出来 → 缩放 → 编码。
 *
 * 参数全部来自 HTTP 查询串和 MCP 参数，也就是用户输入，所以这里不相信调用方：
 * 先查有限性和范围，再按真实尺寸取整并夹紧，任何一步不成立就报错返回。
 * 「离谱矩形」绝不能变成一个巨大的 malloc，也不能让指针跑出图外。
 *
 * 返回：0 成功；1 参数非法；2 解码失败；3 内存不足；4 写文件失败；
 *       5 编码失败；6 写盘不完整（沿用 encode_bgra 的约定）。 */
int moonbit_image_region(const char *src_path, int src_is_bgra, int src_w,
                         int src_h, double x, double y, double w, double h,
                         int dst_w, int quality, int webp,
                         const char *out_path) {
  if (!isfinite(x) || !isfinite(y) || !isfinite(w) || !isfinite(h)) return 1;
  if (x < 0.0 || y < 0.0 || w <= 0.0 || h <= 0.0) return 1;
  if (x > 1.0 || y > 1.0 || w > 1.0 || h > 1.0) return 1;
  if (x + w > 1.0 + 1e-9 || y + h > 1.0 + 1e-9) return 1;
  if (dst_w < 0 || dst_w > 4096) return 1;

  int sw = 0;
  int sh = 0;
  uint8_t *frame = NULL;
  if (src_is_bgra) {
    /* PipeWire 直接给 BGRA：省掉「编码成 JPEG 再解回来」这一趟 */
    sw = (int)src_w;
    sh = (int)src_h;
    if (sw <= 0 || sh <= 0 || sw > 32768 || sh > 32768) return 1;
    frame = read_file(src_path, (size_t)sw * (size_t)sh * 4);
  } else {
    frame = decode_frame_bgra(src_path, &sw, &sh);
  }
  if (frame == NULL) return 2;
  if (sw <= 0 || sh <= 0) {
    free(frame);
    return 2;
  }

  int px = (int)(x * (double)sw);
  int py = (int)(y * (double)sh);
  if (px < 0) px = 0;
  if (px > sw - 1) px = sw - 1;
  if (py < 0) py = 0;
  if (py > sh - 1) py = sh - 1;
  int pw = (int)(w * (double)sw + 0.5);
  int ph = (int)(h * (double)sh + 0.5);
  if (pw < 1) pw = 1;
  if (ph < 1) ph = 1;
  if (px + pw > sw) pw = sw - px;
  if (py + ph > sh) ph = sh - py;
  if (pw < 1 || ph < 1) {
    free(frame);
    return 1;
  }

  /* (size_t) 转换在前，乘积不会按 int 溢出 */
  uint8_t *crop = (uint8_t *)malloc((size_t)pw * (size_t)ph * 4);
  if (crop == NULL) {
    free(frame);
    return 3;
  }
  for (int row = 0; row < ph; row++) {
    memcpy(crop + (size_t)row * (size_t)pw * 4,
           frame + ((size_t)(py + row) * (size_t)sw + (size_t)px) * 4,
           (size_t)pw * 4);
  }
  free(frame);
  int rc = encode_bgra(crop, pw, ph, dst_w, quality, webp, out_path);
  free(crop);
  return rc;
}
