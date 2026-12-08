/* PipeWire 抓帧 shim：常驻一条流，把最新一帧留给 MoonBit 侧按需取走。
 *
 * 设计要点：
 * - 用 pw_thread_loop 托管 loop 和它的线程，MoonBit 的事件循环不受影响
 * - 生产端只更新「最新帧指针」，不做 memcpy；消费端取帧时才拷贝
 * - 同一时刻只持有一个 pw_buffer，下一帧到来时把旧的还回去，避免堆栈
 *
 * 为什么必须走 pw_thread_loop，不能自己 pthread + pw_main_loop：
 *
 * PipeWire 的对象（pw_context / pw_core / pw_stream）都绑在一条 pw_loop 上，
 * 只有这条 loop 的线程 —— 或者持有它那把锁的线程 —— 才有权碰它们。原来是
 * 手搓一条线程跑 pw_main_loop，start/stop 却在 MoonBit 线程上直接调
 * pw_stream_connect / queue_buffer / disconnect / destroy：
 *
 *   - 每次重连 journal 里固定三条 "called from wrong context ... Operation
 *     not permitted"，对应的正是 stop() 里那几次调用：命令没执行；
 *   - 更糟的是「命令没生效，对象照样被释放」：流没有真正断开，loop 线程
 *     还在回调里用那块 spa buffer，主线程已经把 stream 销毁了 —— 生产上
 *     两次崩溃（SIGSEGV 在 save_raw_consistent 读野指针、SIGABRT 在
 *     pw_stream_connect → pw_core_export → calloc 撞坏堆）都是这个次序问题。
 *
 * pw_thread_loop 把「loop 线程 + 一把锁」打包成标准用法：锁住，loop 线程就
 * 停在原地，此时调 pw_* 等同于在 loop 线程里调；不锁就绝对不碰。下面所有
 * pw_* 调用只出现在两个地方 —— 回调和 pw_thread_loop_lock/unlock 区间内。
 *
 * 对 MoonBit 暴露的入口：start / stop / latest / 宽高 / 序号 / 流状态与目标 node。
 */
#include <moonbit.h>
#include <stdint.h>

#if defined(__linux__) && defined(__has_include)
#if __has_include(<pipewire/pipewire.h>)
#define MOONPIPEWIRE_ENABLED 1
#endif
#endif

#ifdef MOONPIPEWIRE_ENABLED

#include <dlfcn.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <pipewire/pipewire.h>
#include <pipewire/thread-loop.h>
#include <spa/param/video/format-utils.h>

#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

/* 运行时动态加载 libpipewire-0.3，不在 moon.pkg 里写死 -lpipewire-0.3，
 * 免得把 Windows/macOS 的链接器一起卡死。 */
static struct {
    int loaded;
    void *lib;
    void (*init)(int *argc, char **argv[]);
    struct pw_thread_loop *(*thread_loop_new)(const char *name, const struct spa_dict *props);
    void (*thread_loop_destroy)(struct pw_thread_loop *loop);
    int (*thread_loop_start)(struct pw_thread_loop *loop);
    void (*thread_loop_stop)(struct pw_thread_loop *loop);
    void (*thread_loop_lock)(struct pw_thread_loop *loop);
    void (*thread_loop_unlock)(struct pw_thread_loop *loop);
    struct pw_loop *(*thread_loop_get_loop)(struct pw_thread_loop *loop);
    struct pw_context *(*context_new)(struct pw_loop *main_loop, struct pw_properties *props, size_t user_data_size);
    void (*context_destroy)(struct pw_context *context);
    struct pw_core *(*context_connect)(struct pw_context *context, struct pw_properties *props, size_t user_data_size);
    struct pw_properties *(*properties_new)(const char *key, ...);
    struct pw_stream *(*stream_new)(struct pw_core *core, const char *name, struct pw_properties *props);
    void (*stream_destroy)(struct pw_stream *stream);
    void (*stream_add_listener)(struct pw_stream *stream, struct spa_hook *listener, const struct pw_stream_events *events, void *data);
    int (*stream_connect)(struct pw_stream *stream, enum pw_direction direction, uint32_t target_id, enum pw_stream_flags flags, const struct spa_pod **params, uint32_t n_params);
    int (*stream_disconnect)(struct pw_stream *stream);
    struct pw_buffer *(*stream_dequeue_buffer)(struct pw_stream *stream);
    int (*stream_queue_buffer)(struct pw_stream *stream, struct pw_buffer *buffer);
    const char *(*stream_state_as_string)(enum pw_stream_state state);
} pw_fn;

static int pw_load(void) {
    if (pw_fn.loaded > 0) return 0;
    if (pw_fn.loaded < 0) return -1;
    void *h = dlopen("libpipewire-0.3.so.0", RTLD_LAZY);
    if (!h) h = dlopen("libpipewire-0.3.so", RTLD_LAZY);
    if (!h) {
        pw_fn.loaded = -1;
        return -1;
    }
    pw_fn.lib = h;
#define PW_SYM(field, sym) do { \
    void *p = dlsym(h, sym); \
    if (!p) { pw_fn.loaded = -1; return -1; } \
    *(void **)(&pw_fn.field) = p; \
} while (0)
    PW_SYM(init, "pw_init");
    PW_SYM(thread_loop_new, "pw_thread_loop_new");
    PW_SYM(thread_loop_destroy, "pw_thread_loop_destroy");
    PW_SYM(thread_loop_start, "pw_thread_loop_start");
    PW_SYM(thread_loop_stop, "pw_thread_loop_stop");
    PW_SYM(thread_loop_lock, "pw_thread_loop_lock");
    PW_SYM(thread_loop_unlock, "pw_thread_loop_unlock");
    PW_SYM(thread_loop_get_loop, "pw_thread_loop_get_loop");
    PW_SYM(context_new, "pw_context_new");
    PW_SYM(context_destroy, "pw_context_destroy");
    PW_SYM(context_connect, "pw_context_connect");
    PW_SYM(properties_new, "pw_properties_new");
    PW_SYM(stream_new, "pw_stream_new");
    PW_SYM(stream_destroy, "pw_stream_destroy");
    PW_SYM(stream_add_listener, "pw_stream_add_listener");
    PW_SYM(stream_connect, "pw_stream_connect");
    PW_SYM(stream_disconnect, "pw_stream_disconnect");
    PW_SYM(stream_dequeue_buffer, "pw_stream_dequeue_buffer");
    PW_SYM(stream_queue_buffer, "pw_stream_queue_buffer");
    PW_SYM(stream_state_as_string, "pw_stream_state_as_string");
#undef PW_SYM
    pw_fn.loaded = 1;
    return 0;
}

struct pwshim {
    /* loop 线程和它跑的那条 loop。所有 pw_* 对象都挂在这条 loop 上，
     * 动它们必须持有这把锁（见文件头的「为什么必须走 thread_loop」）。 */
    struct pw_thread_loop *loop;
    struct pw_context *context;
    struct pw_stream *stream;
    struct spa_hook stream_listener;

    int started;

    /* 下面这把是给 MoonBit 线程和 loop 线程交接「最新帧」用的，跟
     * pw_thread_loop 那把锁是两回事：它只保护纯数据（指针、宽高、序号、
     * 时间戳），从来不会把 pw_* 调用包在里面。一旦有人拿着它去调 pw_*，
     * 就会和持有 loop 锁的线程形成 ABBA 死锁。
     *
     * 它是静态量的零初始化，等于 PTHREAD_MUTEX_INITIALIZER：整个进程
     * 生命周期只用这一把，不 init 也不 destroy —— 重建一把正在被用的锁
     * 是未定义行为，原来 start() 里的 memset 正好踩了这个。 */
    pthread_mutex_t lock;
    struct pw_buffer *held;   /* 当前持有的最新帧缓冲 */
    int width;
    int height;
    int stride;
    uint64_t seq;
    int64_t ts_ms;
    /* 流自己报告的状态（enum pw_stream_state 的整数值）。
     *
     * 光看 seq 涨不涨说明不了「我们申请的那个 node 在送帧」：会话管理器
     * 不认 PW_KEY_TARGET_OBJECT 时，autoconnect 会把流挂到别的屏幕源上，
     * 帧照样来，只是不是我们要的那块屏。状态跟着流走，才说得清这条流
     * 到底连上没有、有没有在送。 */
    int state;
    /* 连接时请求的 node id。只看状态不够的场景靠它：
     * 状态是 streaming、node 却不是 portal 给的那个，就是接错了源。 */
    int target_node;
    char err[256];
};

static struct pwshim g;

static int64_t now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

/* 这几个回调都由 pw_thread_loop 的线程回调，本来就跑在 loop 上下文里，
 * 里面的 pw_stream_* 不需要额外加锁；只有要交给 MoonBit 侧的数据才过
 * g.lock。 */

static void on_process(void *userdata) {
    struct pwshim *s = userdata;
    struct pw_buffer *b = pw_fn.stream_dequeue_buffer(s->stream);
    if (b == NULL) {
        return;
    }
    struct spa_buffer *buf = b->buffer;
    if (buf->datas[0].data == NULL || buf->datas[0].chunk->size == 0) {
        pw_fn.stream_queue_buffer(s->stream, b);
        return;
    }

    pthread_mutex_lock(&s->lock);
    struct pw_buffer *old = s->held;
    s->held = b;
    s->seq++;
    s->ts_ms = now_ms();
    pthread_mutex_unlock(&s->lock);

    /* 旧缓冲还给 PipeWire，让它继续复用 */
    if (old != NULL) {
        pw_fn.stream_queue_buffer(s->stream, old);
    }
}

/* buffer 被收回时清掉我们手里那个指针。
 *
 * 这是唯一可信的「这块 buffer 不再属于我们」的信号。之前靠流状态判断
 * （ERROR / UNCONNECTED）是错的：PipeWire 作废 buffer 走的是
 * clear_buffers()（先 emit_remove_buffer，再 unmap_data，再把 n_buffers
 * 置 0，spa_buffer 结构体本身也一并 free），而节点消失时流状态可能停在
 * PAUSED 甚至还是 STREAMING —— 实测 portal 会话重建那一刻销毁路径读到的
 * state 是 2，按状态判断完全命不中。
 *
 * 回调跑在 loop 线程；读帧侧持 g.lock 做 memcpy，munmap 会被这个回调卡在
 * 锁后面等着，所以它同时挡住了「读一半被 unmap 拦腰截断」。 */
static void on_remove_buffer(void *userdata, struct pw_buffer *buffer) {
    struct pwshim *s = userdata;
    pthread_mutex_lock(&s->lock);
    if (s->held == buffer) {
        s->held = NULL;
    }
    pthread_mutex_unlock(&s->lock);
}

static void on_param_changed(void *userdata, uint32_t id, const struct spa_pod *param) {
    struct pwshim *s = userdata;
    if (param == NULL || id != SPA_PARAM_Format) {
        return;
    }
    struct spa_video_info info;
    uint32_t media_type, media_subtype;
    if (spa_format_parse(param, &media_type, &media_subtype) < 0) {
        return;
    }
    if (media_type != SPA_MEDIA_TYPE_video || media_subtype != SPA_MEDIA_SUBTYPE_raw) {
        return;
    }
    if (spa_format_video_raw_parse(param, &info.info.raw) < 0) {
        return;
    }
    pthread_mutex_lock(&s->lock);
    s->width = info.info.raw.size.width;
    s->height = info.info.raw.size.height;
    pthread_mutex_unlock(&s->lock);
}

static void on_state_changed(void *userdata, enum pw_stream_state old,
                             enum pw_stream_state state, const char *error) {
    struct pwshim *s = userdata;
    (void)old;
    // 状态本身要留下来：查询侧在另一个线程，跟其它字段一样走锁
    pthread_mutex_lock(&s->lock);
    s->state = (int)state;
    /* 这里按状态兜一层，但它不充分：实测流死那一刻状态可以是 PAUSED，
     * 按状态判断会漏。真正兜住 buffer 寿命的是 on_remove_buffer，
     * 这里只是顺手把明显已经不能用的状态也清掉。 */
    if (state == PW_STREAM_STATE_ERROR || state == PW_STREAM_STATE_UNCONNECTED) {
        s->held = NULL;
    }
    pthread_mutex_unlock(&s->lock);
    if (error != NULL) {
        snprintf(s->err, sizeof(s->err), "%s: %s", pw_fn.stream_state_as_string(state), error);
    }
}

static const struct pw_stream_events stream_events = {
    PW_VERSION_STREAM_EVENTS,
    .state_changed = on_state_changed,
    .param_changed = on_param_changed,
    .process = on_process,
    .remove_buffer = on_remove_buffer,
};

/* 按 0600 开一个输出文件。
 *
 * 原始帧是整屏裸像素，落到 fopen 默认的 0644 上，同机别的用户就能读。
 * 目录本身现在也是 0700，这里是第二层。 */
static FILE *open_private(const char *path) {
    if (path == NULL || *path == '\0') return NULL;
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0600);
    if (fd < 0) return NULL;
    fchmod(fd, 0600);
    FILE *f = fdopen(fd, "wb");
    if (f == NULL) {
        close(fd);
        return NULL;
    }
    return f;
}

/* 把挂在 loop 上的对象拆干净。调用方必须——而且只能在——持有
 * pw_thread_loop 的锁时调用：queue_buffer / disconnect / destroy 全要求
 * loop 上下文，裸调就是这次两三行 wrong context 的来源。
 *
 * 不把 held 还回去。还 buffer 只在流还活着的时候有意义：这条路径上
 * stream 马上就要 destroy，它自己的 buffer 池跟着一起收，我们再 queue
 * 一次纯属多余。而「多余」在流已经死掉的情况下是致命的 —— node 那头早
 * 把池收了，held 指向的内存已经释放，pw_stream_queue_buffer 一进去就
 * SEGV（17:53 那次转储就是这个：portal 会话被重建，held 悬空，
 * fall_back 里的 disconnect 把野指针还了回去）。
 *
 * 保留参数只是为了说明调用方摘下来的是什么，实际不使用。 */
static void destroy_objects_locked(struct pw_buffer *held) {
    (void)held;
    if (g.stream != NULL) {
        pw_fn.stream_disconnect(g.stream);
        pw_fn.stream_destroy(g.stream);
        g.stream = NULL;
    }
    if (g.context != NULL) {
        /* context 是我们自己 pw_context_new 出来的，每轮重连一个，
         * 必须在这里销毁。原来用 pw_stream_new_simple，它内部又建了
         * 一套 context + core，我们拿不到句柄，于是每轮重连漏一个。 */
        pw_fn.context_destroy(g.context);
        g.context = NULL;
    }
}

/* 停止的顺序在下面，启动要先停旧的，所以提前声明。 */
int32_t moonbit_pw_shim_stop(void);

/* 启动抓帧流。返回 0 成功，负数是 -errno 或自定义错误码。 */
MOONBIT_FFI_EXPORT
int32_t moonbit_pw_shim_start(int32_t node_id, const char *app_name) {
    /* 已经在跑就先停干净。
     *
     * 原来是 `if (g.started) return 0;`，直接报成功：调用方以为重连上了，
     * 实际上还是那条（可能已经死掉的）流，之后一帧都拿不到。会话过期、
     * KWin 重启这类场景正好会走这条路，于是“重连”永远是假的。 */
    if (g.started) {
        moonbit_pw_shim_stop();
    }
    /* 逐字段重置，不再 memset 整个结构。
     *
     * memset 会把 g.lock 和 g.held 一起清零：抹掉一把正在用的互斥锁是
     * 未定义行为，而丢掉 held 等于把 PipeWire 的一个 buffer 永久留在了
     * 半路上（那边永远收不回去）。g.lock 不重建，理由写在结构体上。 */
    g.loop = NULL;
    g.context = NULL;
    g.stream = NULL;
    g.held = NULL;
    g.started = 0;
    g.width = 0;
    g.height = 0;
    g.stride = 0;
    g.seq = 0;
    g.ts_ms = 0;
    /* 还没连上的流确实就是这个状态 */
    g.state = PW_STREAM_STATE_UNCONNECTED;
    /* target_node 在起线程之前写，之后只有读，不需要额外同步 */
    g.target_node = (int)node_id;
    g.err[0] = '\0';

    if (pw_load() != 0) {
        return -10;
    }
    pw_fn.init(NULL, NULL);
    g.loop = pw_fn.thread_loop_new("screen-kacha-pw", NULL);
    if (g.loop == NULL) {
        return -1;
    }

    char node[16];
    snprintf(node, sizeof(node), "%d", (int)node_id);
    // 应用名只影响这条流在 pw-dump / pavucontrol 里怎么显示，不影响权限
    const char *app = (app_name && *app_name) ? app_name : "moonpipewire";
    char stream_name[128];
    snprintf(stream_name, sizeof(stream_name), "%s-capture", app);

    /* 建 context、建流、连流，一律在 loop 锁里。
     *
     * 这三步都要 loop 上下文；而且必须在 pw_thread_loop_start 之前做完 ——
     * 线程一起来就在跑 loop，那时再建对象就是和 loop 线程并发访问。 */
    int32_t rc = 0;
    struct pw_core *core = NULL;
    pw_fn.thread_loop_lock(g.loop);
    g.context = pw_fn.context_new(pw_fn.thread_loop_get_loop(g.loop), NULL, 0);
    if (g.context == NULL) {
        rc = -2;
        goto unlock;
    }
    core = pw_fn.context_connect(g.context, NULL, 0);
    if (core == NULL) {
        rc = -3;
        goto unlock;
    }
    /* 不用 pw_stream_new_simple：那个函数会自己再建一个 context + core，
     * 句柄拿不到，销毁也就无从谈起（每轮重连漏一个 context 的老毛病）。 */
    g.stream = pw_fn.stream_new(
        core, stream_name,
        pw_fn.properties_new(PW_KEY_MEDIA_TYPE, "Video", PW_KEY_MEDIA_CATEGORY, "Capture",
                          PW_KEY_MEDIA_ROLE, "Screen", PW_KEY_TARGET_OBJECT, node,
                          PW_KEY_APP_NAME, app, NULL));
    if (g.stream == NULL) {
        rc = -4;
        goto unlock;
    }
    pw_fn.stream_add_listener(g.stream, &g.stream_listener, &stream_events, &g);

    {
        uint8_t params_buf[1024];
        struct spa_pod_builder b = SPA_POD_BUILDER_INIT(params_buf, sizeof(params_buf));
        const struct spa_pod *params[1];
        params[0] = spa_pod_builder_add_object(
            &b, SPA_TYPE_OBJECT_Format, SPA_PARAM_EnumFormat,
            SPA_FORMAT_mediaType, SPA_POD_Id(SPA_MEDIA_TYPE_video),
            SPA_FORMAT_mediaSubtype, SPA_POD_Id(SPA_MEDIA_SUBTYPE_raw),
            SPA_FORMAT_VIDEO_format,
            SPA_POD_CHOICE_ENUM_Id(3, SPA_VIDEO_FORMAT_BGRx, SPA_VIDEO_FORMAT_BGRx,
                                   SPA_VIDEO_FORMAT_RGBx),
            0);

        if (pw_fn.stream_connect(g.stream, PW_DIRECTION_INPUT, PW_ID_ANY,
                              PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_MAP_BUFFERS, params,
                              1) < 0) {
            rc = -5;
            goto unlock;
        }
    }

unlock:
    if (rc != 0) {
        /* 走到这儿还没连上，on_process 不可能跑过，held 一定是空的 */
        destroy_objects_locked(NULL);
    }
    pw_fn.thread_loop_unlock(g.loop);
    if (rc != 0) {
        pw_fn.thread_loop_destroy(g.loop);
        g.loop = NULL;
        return rc;
    }

    /* 线程放在最后启动。start 内部要拿同一把锁，锁着调会把自己等死。
     *
     * 从这里开始 loop 线程真的在跑，回调随时可能进来。 */
    if (pw_fn.thread_loop_start(g.loop) < 0) {
        pw_fn.thread_loop_lock(g.loop);
        destroy_objects_locked(NULL);
        pw_fn.thread_loop_unlock(g.loop);
        pw_fn.thread_loop_stop(g.loop);
        pw_fn.thread_loop_destroy(g.loop);
        g.loop = NULL;
        return -6;
    }
    g.started = 1;
    return 0;
}

/* 把最新一帧拷进调用方缓冲区，返回写入字节数；没有帧返回 0。 */
MOONBIT_FFI_EXPORT
int32_t moonbit_pw_shim_latest(uint8_t *dst, int32_t cap) {
    if (!g.started || dst == NULL || cap <= 0) {
        return 0;
    }
    int32_t n = 0;
    pthread_mutex_lock(&g.lock);
    if (g.held != NULL) {
        struct spa_buffer *buf = g.held->buffer;
        uint32_t size = buf->datas[0].chunk->size;
        /* 两边都是无符号比：size 是 uint32_t，写成 (int32_t)size <= cap
         * 时，一个 ≥ 2^31 的尺寸会先变成负数，比较结果恒真，接着 memcpy
         * 就按 caller 的 cap 之外的长度读 —— 源缓冲没这么大就是越界读。
         * cap 进来时已经保证 > 0，直接转 uint32_t 不会变负。 */
        if (size > 0 && size <= (uint32_t)cap) {
            memcpy(dst, buf->datas[0].data, size);
            n = (int32_t)size;
        }
    }
    pthread_mutex_unlock(&g.lock);
    return n;
}

MOONBIT_FFI_EXPORT
int32_t moonbit_pw_shim_width(void) {
    int32_t v;
    pthread_mutex_lock(&g.lock);
    v = g.width;
    pthread_mutex_unlock(&g.lock);
    return v;
}

MOONBIT_FFI_EXPORT
int32_t moonbit_pw_shim_height(void) {
    int32_t v;
    pthread_mutex_lock(&g.lock);
    v = g.height;
    pthread_mutex_unlock(&g.lock);
    return v;
}

MOONBIT_FFI_EXPORT
int64_t moonbit_pw_shim_seq(void) {
    int64_t v;
    pthread_mutex_lock(&g.lock);
    v = (int64_t)g.seq;
    pthread_mutex_unlock(&g.lock);
    return v;
}

/* 流当前状态，取值是 enum pw_stream_state 的整数值。
 *
 * 3 = PW_STREAM_STATE_STREAMING（见 <pipewire/stream.h>；-1 错误、0 未连接、
 * 1 连接中、2 暂停）。它是 seq 之外的另一条独立信号：seq 只能证明「有某条流
 * 在送帧」，而这个状态说的是我们这条流自己连上没有、有没有被挂起。 */
MOONBIT_FFI_EXPORT
int32_t moonbit_pw_shim_state(void) {
    int32_t v;
    pthread_mutex_lock(&g.lock);
    v = (int32_t)g.state;
    pthread_mutex_unlock(&g.lock);
    return v;
}

/* 连接时请求的 node id；一次都没连过返回 0。 */
MOONBIT_FFI_EXPORT
int32_t moonbit_pw_shim_target_node(void) {
    return (int32_t)g.target_node;
}

MOONBIT_FFI_EXPORT
int64_t moonbit_pw_shim_ts_ms(void) {
    int64_t v;
    pthread_mutex_lock(&g.lock);
    v = g.ts_ms;
    pthread_mutex_unlock(&g.lock);
    return v;
}

/* 最近一次错误信息（空字符串表示没有）。 */
MOONBIT_FFI_EXPORT
const char *moonbit_pw_shim_error(void) {
    return g.err;
}

/* 把最新一帧原始字节写到固定路径，交给 magick 转码用。
 * 返回写入字节数，没有帧返回 0。 */
MOONBIT_FFI_EXPORT
int32_t moonbit_pw_save_raw(const char *path) {
    /* 和 latest 同一个闸：流没起来就当没有帧。少这一道，旧流已经销毁、
     * 新流还没建的空档里，会去读一个属于上一轮的 held。 */
    if (!g.started) {
        return 0;
    }
    int32_t n = 0;
    pthread_mutex_lock(&g.lock);
    if (g.held != NULL) {
        struct spa_buffer *buf = g.held->buffer;
        uint32_t size = buf->datas[0].chunk->size;
        if (size > 0) {
            FILE *f = (path && *path) ? open_private(path) : NULL;
            if (f != NULL) {
                if (fwrite(buf->datas[0].data, 1, size, f) == size) {
                    n = (int32_t)size;
                }
                fclose(f);
            }
        }
    }
    pthread_mutex_unlock(&g.lock);
    return n;
}

/* 一次调用同时拿到「尺寸」和「像素」，返回写入字节数。
 *
 * 为什么要有这个函数：原来 MoonBit 侧是先 size() 再 save_raw()，
 * 两次独立加锁，中间隔着一次完整落盘（8MB 写）。桌面在这段时间改分辨率
 * （切缩放倍率、拔插外接屏），第二次拿到的就是「旧尺寸配新像素」——
 * 解码按错误尺寸走，产出花屏，或者干脆读越界。
 *
 * 现在「读尺寸 + 写像素」放在同一把锁里，两者必然来自同一帧。
 *
 * 尺寸通过 saved_w/saved_h 这两个静态变量回传，调用方紧接着用
 * moonbit_pw_saved_w/h 取走。
 *
 * 为什么不用出参指针：MoonBit 的 Bytes 是它自己管理的内存，
 * 从 C 侧直接往里写会踩坏（实测直接 SEGV）。静态变量最简单也最安全 ——
 * 抓帧是串行的，同一时刻只有一个人在调这个函数。
 */
static int32_t saved_w = 0;
static int32_t saved_h = 0;

MOONBIT_FFI_EXPORT
int32_t moonbit_pw_save_raw_consistent(const char *path) {
  if (path == NULL || *path == 0) return -1;
  /* 同上：没有流就没有帧，返回值沿用本函数的「失败/没帧」约定（-1）。 */
  if (!g.started) return -1;
  int32_t n = -1;
  pthread_mutex_lock(&g.lock);
  if (g.held != NULL) {
    struct spa_buffer *buf = g.held->buffer;
    uint32_t size = buf->datas[0].chunk->size;
    if (size > 0) {
      FILE *f = open_private(path);
      if (f != NULL) {
        if (fwrite(buf->datas[0].data, 1, size, f) == size) {
          /* 尺寸也在这把锁里读，保证和刚写出去的像素是同一帧 */
          saved_w = g.width;
          saved_h = g.height;
          n = (int32_t)size;
        }
        fclose(f);
      }
    }
  }
  pthread_mutex_unlock(&g.lock);
  return n;
}

/* 上一次 save_raw_consistent 写出的那一帧的宽度。0 表示没写过。 */
MOONBIT_FFI_EXPORT
int32_t moonbit_pw_saved_w(void) { return saved_w; }

/* 上一次 save_raw_consistent 写出的那一帧的高度。 */
MOONBIT_FFI_EXPORT
int32_t moonbit_pw_saved_h(void) { return saved_h; }

/* 结束一个残留的 portal 助手进程。 */
MOONBIT_FFI_EXPORT
int32_t moonbit_pw_kill(int32_t pid) {
    if (pid <= 0) return -1;
    return (int32_t)kill((pid_t)pid, SIGTERM);
}

/* 停掉抓帧流：先断流并回收对象，再停线程、销毁 loop。 */
MOONBIT_FFI_EXPORT
int32_t moonbit_pw_shim_stop(void) {
    /* 先把 held 从自家锁里摘下来并置空。这一段是纯数据操作（摘一个指针），
     * 不涉及任何 pw 调用，所以不需要 loop 锁。
     *
     * 置空之后谁都不会再用这块内存：on_process 下次进来看到 held 为空，
     * 只换新的那个；latest / save_raw 也读不到它了。 */
    pthread_mutex_lock(&g.lock);
    struct pw_buffer *held = g.held;
    g.held = NULL;
    pthread_mutex_unlock(&g.lock);

    if (g.loop == NULL) {
        /* 从来没起来过，或者 start 失败时已经收干净了 */
        g.started = 0;
        return 0;
    }

    /* 拆除全程在 loop 锁里：归还 buffer、断流、销毁 stream 和 context。
     *
     * 原来这几步都在 MoonBit 线程上裸调，PipeWire 一律拒绝执行（wrong
     * context），而对象照样被释放了 —— loop 线程还在回调里访问已经没了的
     * stream / buffer，这就是那两次崩溃的根。现在锁着做：loop 线程停在
     * 原地，拆完才放它走，之后它只会看到 quit。 */
    pw_fn.thread_loop_lock(g.loop);
    destroy_objects_locked(held);
    pw_fn.thread_loop_unlock(g.loop);

    /* 先停线程，再销毁 loop 本体：反过来的话线程还在跑、对象已经释放。
     * stop 内部要拿同一把锁，所以必须在 unlock 之后调 —— 锁是递归的，
     * 持着锁调会把自己等死。 */
    pw_fn.thread_loop_stop(g.loop);
    pw_fn.thread_loop_destroy(g.loop);
    g.loop = NULL;
    g.started = 0;
    return 0;
}

#else /* !MOONPIPEWIRE_ENABLED */

MOONBIT_FFI_EXPORT int32_t moonbit_pw_shim_start(int32_t node_id, const char *app_name) {
    (void)node_id; (void)app_name;
    return -1;
}
MOONBIT_FFI_EXPORT int32_t moonbit_pw_shim_stop(void) { return 0; }
MOONBIT_FFI_EXPORT int32_t moonbit_pw_shim_width(void) { return 0; }
MOONBIT_FFI_EXPORT int32_t moonbit_pw_shim_height(void) { return 0; }
MOONBIT_FFI_EXPORT int64_t moonbit_pw_shim_seq(void) { return 0; }
MOONBIT_FFI_EXPORT int32_t moonbit_pw_shim_state(void) { return 0; }
MOONBIT_FFI_EXPORT int32_t moonbit_pw_shim_target_node(void) { return 0; }
MOONBIT_FFI_EXPORT int64_t moonbit_pw_shim_ts_ms(void) { return 0; }
MOONBIT_FFI_EXPORT const char *moonbit_pw_shim_error(void) { return "pipewire unavailable"; }
MOONBIT_FFI_EXPORT int32_t moonbit_pw_shim_latest(uint8_t *dst, int32_t cap) {
    (void)dst; (void)cap;
    return 0;
}
MOONBIT_FFI_EXPORT int32_t moonbit_pw_save_raw(const char *path) {
    (void)path;
    return -1;
}
MOONBIT_FFI_EXPORT int32_t moonbit_pw_save_raw_consistent(const char *path) {
    (void)path;
    return -1;
}
MOONBIT_FFI_EXPORT int32_t moonbit_pw_saved_w(void) { return 0; }
MOONBIT_FFI_EXPORT int32_t moonbit_pw_saved_h(void) { return 0; }
MOONBIT_FFI_EXPORT int32_t moonbit_pw_kill(int32_t pid) {
    (void)pid;
    return -1;
}

#endif
