///|
/// 一帧抓好的画面
pub struct Frame {
  bytes : Bytes
  ts : Int64
}

///|
/// 采集状态：一帧缓存 + 统计 + 一把锁
///
/// spectacle 是单实例应用，同时拉起多个会互相卡死（实测三个并发就永久挂住）。
/// 所以采集必须串行，且并发请求只能合并成一次采集：抢到锁后再判一次帧龄。

///|
/// PipeWire 取帧的状态。
///
/// 「现在到底用不用它」不在这里，而在 `Store::src`：一个值说清来源，
/// 免得 `on` / `fake` / 别处的标志各说各话。这里只留流的句柄和它的失败计数。
pub struct PipeWireState {
  /// 连续失败次数，到阈值就回落 spectacle
  mut fails : Int32
  /// 抓帧句柄
  stream : @pipewire.PipeWire
  mut raw_seq : Int32
  /// 最近一帧原始像素的位置和尺寸。
  ///
  /// 每帧写一个新文件，不在同一个路径上覆盖：请求方可能在泵写下一帧的时候
  /// 才去读文件，共用一个路径就会读到「上一帧的尺寸配这一帧的像素」。
  mut raw_frame : (String, Int32, Int32)?
  /// 上一帧的位置。留着不删：可能有请求刚拿到它的路径还没读完。
  mut raw_prev : String?
}

///|
pub struct Store {
  shot : String
  lock : @async.Mutex
  /// 测试用假帧源：设了就不跑 spectacle，直接读这个文件
  fake : String?
  /// 运行时目录（/run/user/<uid>），用来确认 Wayland socket 是否已经就绪
  wl_dir : String
  /// PipeWire 那一簇状态：流、连续失败计数、原始帧轮转。
  ///
  /// 从 `Store` 上摘出来单独命名，是因为它们是同一件事的几个部分：
  /// 看门狗判定「流死了」之后要断流、要重连，只看这一个结构就够。
  pw_state : PipeWireState
  /// 当前取帧来源：推模式还是拉模式、`/health` 上叫什么，都由它回答
  mut src : FrameSource
  /// 连续多少轮被看门狗判定「推模式流停了」。
  ///
  /// 恢复只给一次机会：重连之后下一轮还是没帧，就直接退回拉模式。
  /// 不然「重连 → 5 秒没帧 → 再重连」会变成一个安静的自转，
  /// 画面照样不动，日志倒是很热闹。
  mut dead_rounds : Int32
  /// 最近一次请求的时间戳（毫秒），泵据此决定抓多勤
  mut last_req : Int64
  mut frame : Frame?
  mut cap_ms : Int64
  mut count : Int32
  mut fails : Int32
  /// 连续失败次数，成功一次就清零。
  ///
  /// `fails` 是累计值，只增不减，看不出「现在是不是还在坏」。
  /// 这两个分开：累计值给「出过多少次问题」，连续值给「现在有没有好」。
  mut consec_fails : Int32
  /// 上一次真正发起抓帧的时刻。请求驱动的抓帧有频率上限，靠它算间隔。
  mut last_capture : Int64
  /// 后台泵的节奏，用来判断帧是不是该更新了
  pump_ms : Int32
  mut err : String
  mut seq : Int32
  /// 光标合成失败的次数和最后一次原因。
  ///
  /// 合成失败原来是完全静默的：素材打不开、或者坐标有了但贴图失败，
  /// 调用方拿到的仍是一张普通截图（200），从外面看不出区别。托盘那边的开关
  /// 还显示「已开启」。这里记下来，`/health` 才答得出「为什么没箭头」。
  mut cursor_fails : Int32
  mut cursor_err : String
  /// 已经报过「读不到」的文档名。
  ///
  /// `/llms.txt`、`/skill.md` 是 agent 会反复拉的，每次 fallback 都打一行
  /// 会把 journal 冲掉，所以同一个文件只报第一次。
  missing_docs : Map[String, Bool]
  /// 素材（光标 PNG）和文档所在目录。相对文件名都按它拼。
  data_dir : String
  /// 编进二进制的文档与光标素材（名字 → 字节）。
  ///
  /// 以前这些是 pages.mbt 里手抄的硬编码兜底，改磁盘文件忘了改兜底就会漂移。
  /// 现在磁盘读不到时直接用构建时嵌入的那一份，两边永远是同一份。
  embedded : Map[String, Bytes]
  /// 素材实际所在的目录：磁盘上有就用 data_dir，否则是释放出来的临时目录
  mut asset_dir : String
  /// 临时输出文件的目录。
  ///
  /// 不再直接落在 /tmp 根下：那个目录谁都能读、谁都能写，截图 0644 摆着，
  /// 名字又是可预测的（时间戳 + pid + 序号），本地别的用户可以读到屏幕内容，
  /// 也能预置符号链接把写入引走。这里用服务自己的目录，权限 0700。
  tmp_dir : String
}

///|
pub fn Store::new(
  shot~ : String,
  fake~ : String? = None,
  wl_dir~ : String = default_runtime_dir(),
  pw~ : Bool = false,
  tmp_dir~ : String = "/tmp/screen-kacha",
  pump_ms~ : Int32 = 500,
  data_dir~ : String = ".",
) -> Store {
  {
    shot,
    lock: @async.Mutex(),
    fake,
    wl_dir,
    pw_state: {
      fails: 0,
      stream: @pipewire.PipeWire::new(app_name="screen-kacha"),
      raw_seq: 0,
      raw_frame: None,
      raw_prev: None,
    },
    src: if pw {
      Pipewire
    } else if fake is Some(_) {
      Fake
    } else {
      Spectacle
    },
    dead_rounds: 0,
    last_req: 0L,
    frame: None,
    cap_ms: 0L,
    count: 0,
    fails: 0,
    consec_fails: 0,
    last_capture: 0L,
    pump_ms,
    err: "",
    seq: 0,
    tmp_dir,
    cursor_fails: 0,
    cursor_err: "",
    missing_docs: Map([]),
    data_dir,
    embedded: @embed.decode_all(emb_paths, emb_data),
    asset_dir: data_dir,
  }
}

///|
fn Store::fresh(self : Store, max_age_ms : Int64) -> Bool {
  match self.frame {
    Some(f) => @async.now() - f.ts <= max_age_ms
    None => false
  }
}

///|
/// 请求驱动抓帧的最小间隔。
///
/// `age` 是公开查询参数，把它压到几十毫秒就等于「每个请求都重抓一次」：
/// PipeWire 路径每次 8MB 原始帧落盘 + 一次全尺寸重编码，spectacle 路径一次
/// 七八百毫秒，而且整段都在采集锁里，后面排队的请求一起被堵。
/// 没有认证的服务，一个 curl 循环就能把机器持续打满。
const MIN_CAPTURE_GAP_MS : Int64 = 250

///|
/// 距上次抓帧还不到最小间隔，这次就别抓了。
pub fn capture_too_soon(last_capture_ms : Int64, now_ms : Int64) -> Bool {
  if last_capture_ms <= 0L {
    return false
  }
  now_ms - last_capture_ms < MIN_CAPTURE_GAP_MS
}

///|
/// 保证有一帧不旧于 max_age_ms 的画面
pub async fn Store::ensure(self : Store, max_age_ms : Int64) -> Unit {
  self.ensure_frame(max_age_ms, throttle=false)
}

///|
/// 采集的实际入口：抢锁 → 再判一次 → 抓。
///
/// `throttle` 是「这次抓帧受不受请求侧的频率上限约束」。泵不受（它的节奏由
/// `--pump` 定，是运维自己选的），请求侧受。
async fn Store::ensure_frame(
  self : Store,
  max_age_ms : Int64,
  throttle~ : Bool,
) -> Unit {
  if self.fresh(max_age_ms) {
    return
  }
  self.lock.acquire()
  defer self.lock.release()
  // 抢到锁之后再判一次，把并发请求合并成一次采集
  if self.fresh(max_age_ms) {
    return
  }
  // 频率上限也必须在锁内判。
  //
  // 原来这一判在抢锁之前：一批并发请求全都看到「距上次抓帧超过 250ms」，
  // 于是全都排队进锁，各自抓一次 —— 上限等于没有，一串 curl 就能把机器
  // 按住（spectacle 一次七八百毫秒，全在采集锁里）。挪进来之后，第一个
  // 抓完刷新了 `last_capture`，后面排队的要么直接用新帧（上面的 fresh），
  // 要么被这一行挡住。
  if throttle && capture_too_soon(self.last_capture, @async.now()) {
    return
  }
  self.capture()
}

///|
/// 桌面还没起来时 Wayland socket 不存在，这时硬拉 spectacle 会被 Qt 直接 abort
/// （开机时就会看到崩溃框和 coredump）。先确认 socket 在，再决定要不要抓。
async fn wayland_ready(dir : String) -> Bool {
  // 不能只认 wayland-0..3：编号在 compositor 每次重启后递增，
  // 跑过几轮 KWin 崩溃的机器上出现 wayland-5、wayland-7 是常态。
  // 那时这里返回 false，capture 会直接记「socket 还没就绪」返回，
  // 连 spectacle 都不拉，桌面好得很，服务却永久抓不到图。
  let names = try {
    let d = @fs.opendir(dir)
    let all = d.read_all()
    d.close()
    all
  } catch {
    _ => []
  }
  for name in names {
    // 只要 wayland-数字 这种：目录里还有 wayland-1.lock、wayland-cursor.sock
    // 之类的东西，见着就算会把「没 socket」误判成「就绪」
    if !name.has_prefix("wayland-") || name.has_suffix(".lock") {
      continue
    }
    let tail = name[8:]
    if tail.length() == 0 || tail.length() > 2 {
      continue
    }
    let mut digits = true
    for i = 0; i < tail.length(); i = i + 1 {
      let c = tail[i].to_int()
      if c < 48 || c > 57 {
        digits = false
      }
    }
    if digits {
      return true
    }
  }
  false
}

///|
async fn Store::capture(self : Store) -> Unit {
  self.last_capture = @async.now()
  let t0 = @async.now()
  // 按来源分派，一条来源一个分支。
  //
  // 以前这里是「pw_state.on 一层、Wayland 就绪一层、fake 一层」的 if 套 if，
  // 每一层都在问「这次是不是该走我」，加一种来源就得在中间插一段。
  match self.src {
    Pipewire => self.capture_pipewire(t0)
    Fake => self.capture_fake(t0)
    Spectacle => self.capture_spectacle(t0)
  }
}

///|
/// 假帧源：直接从固定文件读一帧。测试用，不碰桌面，也不碰 PipeWire。
async fn Store::capture_fake(self : Store, t0 : Int64) -> Unit {
  let path = match self.fake {
    Some(p) => p
    None => {
      // 来源标成 fake 却没有文件：这是状态被摆错，不是画面出问题，
      // 但照样要留痕，否则 /health 会说 ok 而帧永远不变。
      self.record_fail("来源是 fake，却没有给假帧文件")
      return
    }
  }
  let data = try {
    let f = @fs.open(path, mode=ReadOnly)
    let bytes = f.read_all().binary()
    f.close()
    bytes
  } catch {
    err => {
      self.record_fail("读假帧失败: \{err}")
      return
    }
  }
  self.record_ok(data, @async.now() - t0)
}

///|
/// 跨平台拉模式兜底：在非 Linux 上直接调 `justjavac/screenshots` 抓全屏 PNG，
/// 再用 `moonimage` 转成标准 JPEG 放到 `self.shot`。
async fn Store::capture_native_screenshots(self : Store, t0 : Int64) -> Unit {
  if self.fake is Some(_) {
    self.capture_fake(t0)
    return
  }
  let png_tmp = "\{self.tmp_dir}/cap-\{current_pid()}.png"
  let ok = @screenshots.capture_to_file(@screenshots.AllDisplays, png_tmp)
  if !ok {
    remove_quietly(png_tmp)
    self.record_fail(
      "系统截图 API 调用失败（请确认桌面会话与屏幕录制权限）",
    )
    return
  }
  let jpg_tmp = self.shot_tmp()
  if !@image.jpeg_to_file(png_tmp, 0, JPEG_QUALITY, false, jpg_tmp) {
    remove_quietly(png_tmp)
    remove_quietly(jpg_tmp)
    self.record_fail("系统截图 PNG 转码 JPEG 失败")
    return
  }
  remove_quietly(png_tmp)
  if !self.publish_shot(jpg_tmp) {
    return
  }
  let data = try {
    let file = @fs.open(self.shot, mode=ReadOnly)
    let bytes = file.read_all().binary()
    file.close()
    bytes
  } catch {
    err => {
      self.record_fail("读帧文件失败: \{err}")
      return
    }
  }
  self.record_ok(data, @async.now() - t0)
}

///|
/// 拉模式的主路径：Linux 走 spectacle，非 Linux 走系统原生截图 API。
async fn Store::capture_spectacle(self : Store, t0 : Int64) -> Unit {
  // 手里有假帧源却走到真实抓屏，只可能是来源被手工改错了。
  // 宁可用假帧，也不要在这时拉起 spectacle：没有 DISPLAY 的环境里
  // 它的 Qt 初始化会直接 abort，留一个核心转储。
  if self.fake is Some(_) {
    self.capture_fake(t0)
    return
  }
  if !@util.is_linux() {
    self.capture_native_screenshots(t0)
    return
  }
  if !wayland_ready(self.wl_dir) {
    // 把找的目录写出来：uid 或者 XDG_RUNTIME_DIR 不对时，这行是唯一的线索
    self.record_fail(
      "Wayland socket 还没就绪（在 \{self.wl_dir} 里没找到 wayland-数字）",
    )
    return
  }
  // spectacle 是单实例的：别的抓帧客户端占着锁时它会一直等。
  // 没有超时就会永久卡住并一直握着采集锁，所以用 timeout 兜住。
  //
  // -p 是把鼠标指针画进画面。不带的话截出来没有光标，
  // 「看看屏幕上是什么」就少了「现在指着哪」这条信息。
  // -k 1：TERM 之后 1 秒还活着就 KILL。
  // 不带 -k 的话，spectacle 卡在不可中断的地方不响应 TERM，
  // timeout 自己也不返回（实测：`timeout 2 bash -c "trap '' TERM; sleep 8"`
  // 真的跑满 8 秒），这层兜底就是漏的，采集锁会被一直握着。
  // 写临时文件再换名：spectacle 是先建文件再往里写，而请求侧在采集锁外
  // 读 `self.shot`，直写最终路径就会让它们读到半个 JPEG（见 `publish_shot`）。
  let tmp = self.shot_tmp()
  // 自己起 spectacle 并自己计时，不用 `/usr/bin/timeout`。
  //
  // 两个原因，都是实测撞出来的：
  //
  // 一、`timeout` 会吞掉子进程的 stderr，自己只留一句
  //    `timeout: the monitored command dumped core`。而 spectacle 崩的时候
  //    真正的原因（`could not connect to display`、`Could not load the Qt
  //    platform plugin "xcb"`）根本不在 stderr 里 —— 实测 stdout 和 stderr
  //    都是 0 字节，Qt 把这些写到 syslog/journal 去了。
  // 二、要按 `_PID` 从 journal 里捞回来，就得知道 spectacle 自己的 pid。
  //    套一层 timeout 之后我们手里只有 timeout 的 pid，捞不到。
  //
  // 超时仍然要管：没有它会一直握着采集锁。用 `with_timeout_opt` 包住
  // `wait_pid`，超时就 kill —— 和原来 `-k 1 3` 的「3 秒后 TERM，再 1 秒 KILL」
  // 语义对齐。
  let spid = @process.spawn_orphan("/usr/bin/spectacle", [
    "-f", "-b", "-n", "-p", "-o", tmp,
  ]) catch {
    err => {
      remove_quietly(tmp)
      self.record_fail("spectacle 调用失败: \{err}")
      return
    }
  }
  let code = match
    @async.with_timeout_opt(SPECTACLE_TIMEOUT_MS, () => @process.wait_pid(spid)) {
    Some(c) => c
    None => {
      // 超时：先 TERM 再 KILL，然后按超时处理
      let _ = @pipewire.pipewire_kill(spid)
      @async.sleep(1000)
      let _ = @pipewire.pipewire_kill(spid)
      remove_quietly(tmp)
      self.record_fail(
        "spectacle 超过 \{SPECTACLE_TIMEOUT_MS / 1000} 秒未完成（多半被别的抓帧进程占着），已中止",
      )
      return
    }
  }
  if code != 0 {
    remove_quietly(tmp)
    // 原因从 journal 按 pid 捞：Qt 把「为什么起不来」写在那里，不在 stderr。
    // 只记「退出码 134」的话，事故里 727 行一模一样，谁也没看出问题在哪。
    self.record_fail(spectacle_fail_msg(code, journal_tail(spid)))
    return
  }
  if !self.publish_shot(tmp) {
    // 换名失败已经记过账了，这里别再报一次「读帧文件失败」
    return
  }
  let data = try {
    let file = @fs.open(self.shot, mode=ReadOnly)
    let bytes = file.read_all().binary()
    file.close()
    bytes
  } catch {
    err => {
      // 这里不能用 pw_failed：这一轮走的是 spectacle，根本没碰 PipeWire。
      // 旧代码会污染 PipeWire 的失败计数，连累它被误判降级，
      // 日志还会打「PipeWire 连续失败…回落到 spectacle」，把排障带偏。
      self.record_fail("读帧文件失败: \{err}")
      return
    }
  }
  self.record_ok(data, @async.now() - t0)
}

///|
pub fn Store::bytes(self : Store) -> Bytes? {
  match self.frame {
    Some(f) => Some(f.bytes)
    None => None
  }
}

///|
/// 有人在取图，帧却迟迟不更新，说明后台泵停了。
///
/// 光看 `err` 判断不出来：泵线程要是整个卡死，就没有任何一次采集失败，
/// `err` 一直是空的，`/health` 会一直说 ok，而画面停在几分钟前。
///
/// 两个前提都要满足才算停摆：
/// - 最近真的有人在取图（`idle_ms` 小）。没人用的时候泵会主动放慢，
///   帧变旧是应该的，不能报错。
/// - 帧龄超过泵节奏的十倍再加五秒余量，避免把正常的调度抖动算进去。
pub fn frame_is_stalled(
  frame_age_ms : Int64,
  idle_ms : Int64,
  pump_ms : Int32,
) -> Bool {
  if frame_age_ms < 0L {
    // 一帧都还没有：那是「还没抓到」，不是「停摆」
    return false
  }
  let pump = pump_ms.to_int64()
  let demand = idle_ms < pump * 20L
  demand && frame_age_ms > pump * 10L + 5000L
}

///|
pub fn Store::is_stalled(self : Store) -> Bool {
  frame_is_stalled(self.age_ms(), self.idle_ms(), self.pump_ms)
}

///|
/// 光标合成成功一次就把失败计数和原因清掉，跟采集那套一致。
pub fn Store::note_cursor_ok(self : Store) -> Unit {
  self.cursor_fails = 0
  self.cursor_err = ""
}

///|
/// 记一次光标合成失败，并在日志里留一行。
pub fn Store::note_cursor_fail(self : Store, why : String) -> Unit {
  self.cursor_fails = self.cursor_fails + 1
  if should_log_failure(self.cursor_fails, why != self.cursor_err) {
    eprintln("光标合成失败（连续 \{self.cursor_fails} 次）：\{why}")
  }
  self.cursor_err = why
}

///|
pub fn Store::cursor_fails(self : Store) -> Int32 {
  self.cursor_fails
}

///|
pub fn Store::cursor_err(self : Store) -> String {
  self.cursor_err
}

///|
/// 素材和文档的路径。相对文件名按 `data_dir` 拼成绝对路径。
///
/// 原来直接用 `cursor-arrow.png` 这种相对名，只有进程的工作目录正好是安装
/// 目录时才找得到。换一个 unit、或者从别处手动跑，光标就静默失效，
/// 而托盘上的勾还亮着。
pub fn Store::data_path(self : Store, name : String) -> String {
  if self.data_dir == "" || self.data_dir == "." || name.has_prefix("/") {
    name
  } else {
    "\{self.data_dir}/\{name}"
  }
}

///|
/// 素材（光标 PNG）的路径。
///
/// 和文档分开：文档从 `data_dir` 读、读不到用嵌入的；素材是 C 侧按路径打开的，
/// 磁盘上没有就得先落盘。`init_assets` 会决定到底从哪个目录取。
pub fn Store::asset_path(self : Store, name : String) -> String {
  if self.asset_dir == "" || name.has_prefix("/") {
    name
  } else {
    "\{self.asset_dir}/\{name}"
  }
}

///|
/// 把内嵌的素材释放到临时目录，供 C 侧按路径读取。
///
/// C 的 `cursor_overlay` 要的是文件路径，不是内存，所以只能落盘。只补缺失的
/// 文件：磁盘上有（用户自己换过素材）就整个用磁盘那份，不混着来。
pub async fn Store::init_assets(self : Store) -> Unit {
  let probe = "\{self.data_dir}/cursor-arrow.png"
  if (@fs.exists(probe) catch { _ => false }) {
    self.asset_dir = self.data_dir
    return
  }
  self.asset_dir = self.tmp_dir
  for
    name in [
      "cursor-arrow.png", "cursor-mask.png", "cursor-arrow-classic.png", "cursor-mask-classic.png",
    ] {
    let target = "\{self.tmp_dir}/\{name}"
    if (@fs.exists(target) catch { _ => false }) {
      continue
    }
    match self.embedded_bytes(name) {
      Some(bytes) => {
        let _ = @fs.write_file(target, bytes, create_mode=CreateOrTruncate) catch {
          _ => ()
        }
      }
      None => ()
    }
  }
}

///|
/// 取内嵌的字节。键在生成时带前导斜杠（`/skill.md`），这里两种都认。
fn Store::embedded_bytes(self : Store, name : String) -> Bytes? {
  let key = if name.has_prefix("/") { name } else { "/\{name}" }
  match self.embedded.get(key) {
    Some(bytes) => Some(bytes)
    None => self.embedded.get(name)
  }
}

///|
/// 取内嵌的文本（文档）。没有就返回 None。
pub fn Store::embedded_text(self : Store, name : String) -> String? {
  match self.embedded_bytes(name) {
    Some(bytes) => Some(@utf8.decode_lossy(bytes))
    None => None
  }
}

///|
/// 第一次读不到某个文档时返回 true，用来决定要不要打日志。
pub fn Store::note_missing_doc(self : Store, name : String) -> Bool {
  match self.missing_docs.get(name) {
    Some(_) => false
    None => {
      self.missing_docs.set(name, true)
      true
    }
  }
}

///|
/// 抓帧连续失败之后，下一次重试最多等这么久。
///
/// 起因是一次真实事故：有人在没有 DISPLAY 的终端里手动跑服务，spectacle 每
/// 次都因为 `could not connect to display` 被 Qt abort。泵 500ms 一轮、失败
/// 不减速，于是以大约 1.4 秒一个的速度连起了 17 分钟 —— 727 个核心转储，
/// 4.1GB 磁盘，KDE 给每一个都弹一次崩溃报告，用户屏幕整个被刷满。
///
/// 抓不到帧的时候没有理由比「抓到帧之后泵慢下来」更勤快。
const BACKOFF_CAP_MS : Int32 = 30000

///|
/// 连续失败第 n 次之后，下一次抓帧该等多久。
///
/// 只回答「下一次什么时候再试」：`--pump` 仍是基准间隔（用户配的就是它），
/// 退避只是在这个基准上叠加的等待，不改变泵本身的意思，也不动 `cap_ms`
/// （那是「上一次采集花了多久」，是测量值，不是策略）。
///
/// 表（基准 500ms，默认值；第 1 次失败按基准等）：
///
/// | 连续失败 | 倍数 | 等待 |
/// |---|---|---|
/// | 0（正常） | 1× | 500ms |
/// | 1 | 1× | 500ms |
/// | 2 | 2× | 1s |
/// | 3 | 4× | 2s |
/// | 4 | 8× | 4s |
/// | 5 | 16× | 8s |
/// | 6 | 32× | 16s |
/// | 7 及以上 | 封顶 | 30s |
///
/// 绝对上限是 `BACKOFF_CAP_MS`（30 秒）：基准配成 1 秒的机器上 32× 是 32
/// 秒，再往上就是「退避变停摆」了。基准本身超过 30 秒时按基准走 —— 用户
/// 显式配的间隔不该被「退避」反过来缩短。
///
/// 乘法这里有溢出风险：`--pump` 收的是 Int32，配个二十亿的话 2^n 几步就翻负，
/// 负的等待时间在 `sleep` 里是 0，退避等于失效。所以先扩成 Int64 再乘，最后
/// 用上限收口。
pub fn backoff_wait_ms(base_ms : Int32, consec : Int32) -> Int32 {
  let base = base_ms.max(0).to_int64()
  // 0 次（正常）和第 1 次失败都按基准等：第一次失败不给额外惩罚，
  // 偶发抖动不该让画面变卡
  if consec <= 1 {
    return base.to_int()
  }
  let cap = BACKOFF_CAP_MS.to_int64().max(base)
  // 移位次数封顶：再多也没有意义（早被 cap 收口了），而且避免移位量越界
  let shift = (consec - 1).min(8)
  let scaled = base << shift
  scaled.min(cap).to_int()
}

///|
/// 当前连续失败次数。就是 `/health` 里那个 `fails_consecutive`。
///
/// 它统计的是「所有来源连续失败了几次」：spectacle 失败、PipeWire 流转码
/// 失败、假帧读不到都算进来，成功一次清零（`record_ok` 里）。泵只需要
/// 「现在是不是一直在坏」这一个粗粒度信号，正好就是它，所以没为退避另造
/// 一套状态 —— 多一套状态就多一处会和真实情况对不上的地方。
pub fn Store::fails_consecutive(self : Store) -> Int32 {
  self.consec_fails
}

///|
pub fn Store::consec_fails(self : Store) -> Int32 {
  self.consec_fails
}

///|
pub fn Store::age_ms(self : Store) -> Int64 {
  match self.frame {
    Some(f) => @async.now() - f.ts
    None => -1L
  }
}

///|
pub fn Store::cap_ms(self : Store) -> Int64 {
  self.cap_ms
}

///|
pub fn Store::count(self : Store) -> Int32 {
  self.count
}

///|
pub fn Store::fails(self : Store) -> Int32 {
  self.fails
}

///|
pub fn Store::err(self : Store) -> String {
  self.err
}

///|
pub fn Store::shot(self : Store) -> String {
  self.shot
}

///|
pub fn Store::next_tmp(self : Store, ext : String) -> String {
  self.seq += 1
  // 文件名带时间和 pid，别用纯自增序号：进程重启后序号从 1 开始，
  // 会和上一个实例的同名文件撞上。时间戳 + pid + 序号在进程内保证唯一，
  // 跨进程也几乎不会撞。
  //
  // 光靠名字防不住本地攻击者（可预测就是可预测），真正的防线是 `tmp_dir`：
  // 目录由服务自己按 0700 建，别的用户进不去，也放不进东西。C 侧再叠一层
  // O_NOFOLLOW + 0600。
  // 只管发路径，不在这里删旧文件。
  //
  // 原来是「环形滚动，超了删最旧的」，而并发上限是 64、环上只留 10 个：
  // 并发一高，还在被别的请求读的文件就被后面的人删掉了。现在由读回那头
  // 读完即删（见 `read_result`），这里再删只会误伤。
  "\{self.tmp_dir}/out-\{@async.now()}-\{current_pid()}-\{self.seq}.\{ext}"
}

///|
/// 抓帧写到哪：和最终文件同目录的临时文件。
///
/// 同目录是硬要求。`rename` 只有在同一个文件系统内才是原子的，跨目录会拿到
/// EXDEV，那就只能退化成「读完再写一遍」，等于没做这件事。帧目录和临时输出
/// 目录现在恰好是同一个（都来自 `--shm`），但这个函数不依赖这个巧合。
///
/// 结尾故意保住 `.jpg`：spectacle 按扩展名决定输出格式，换个后缀它要么写不出来，
/// 要么写成别的格式，读回来是一张能过 JPEG 头、解出来全黑的东西。
fn Store::shot_tmp(self : Store) -> String {
  self.seq += 1
  "\{self.shot}.tmp.\{@async.now()}-\{current_pid()}-\{self.seq}.jpg"
}

///|
/// 删文件，删不掉就算了。
///
/// 临时文件清不掉不该继续升级成「采集失败」：那条账是给「画面怎么了」用的，
/// 混进一个「磁盘满导致临时文件删不掉」只会把排障带到别处去。
async fn remove_quietly(path : String) -> Unit {
  @fs.remove(path) catch {
    _ => ()
  }
}

///|
/// 把抓好的临时文件原子地换到最终路径上。
///
/// 为什么必须换名：`self.shot` 是一条「抓帧写、请求读」共用的路径。
/// spectacle 和 `bgra_to_jpeg` 都是先建文件再往里写，而请求侧在采集锁外读它
/// （`jpeg_to_file`、`image_dims`）—— 撞上写入窗口就读到半个 JPEG：
/// 轻则一张糊图，重则解码失败回 500。只在并发起来、抓帧又慢的时候偶发，
/// 事后从日志上完全看不出规律。
///
/// 换名之后读方只可能看到「上一帧」或者「这一帧」，不存在中间态。
async fn Store::publish_shot(self : Store, tmp : String) -> Bool {
  try {
    @fs.rename(tmp, self.shot)
    true
  } catch {
    err => {
      // 失败就把临时文件删掉：帧目录是内存盘，半截文件不会自己消失。
      // 旧帧还留在 `self.shot` 上，继续服务比报一张坏图好。
      remove_quietly(tmp)
      // 换名失败是原因，别记成「读帧文件失败」—— 那是下一步才会发生的事
      self.record_fail("帧文件换名失败: \{err}")
      false
    }
  }
}

///|
/// 当前进程号，来自 C 的 getpid()。
fn current_pid() -> Int32 {
  current_pid_raw()
}

///|
extern "c" fn current_pid_raw() -> Int32 = "moonbit_current_pid"

///|
/// 删掉目录里匹配「前缀 + 后缀」的文件，返回删掉的数量。
#borrow(dir, prefix, suffix)
extern "c" fn clean_stale_frames_raw(
  dir : Bytes,
  prefix : Bytes,
  suffix : Bytes,
) -> Int32 = "moonbit_clean_stale_frames"

///|
/// 清掉上次运行留下的临时文件。
///
/// 原始帧每帧 8MB，文件名里的序号每个进程都从 1 重来，上个进程跑到几千号的
/// 那些再也不会被覆盖，会一直躺在 tmpfs（也就是内存）里。临时输出正常情况
/// 读完就删了，但进程被 kill 时会留下几个。启动时各扫一遍。
pub fn clean_stale_frames(
  dir : String,
  prefix : String,
  suffix : String,
) -> Int32 {
  clean_stale_frames_raw(
    @util.cstr(dir),
    @util.cstr(prefix),
    @util.cstr(suffix),
  )
}

///|
/// spectacle 失败那一行的文案。
///
/// 抽出来是为了能单测：这条文案是这次事故里唯一缺的东西 —— 727 行
/// 「spectacle 退出码 134」里没有一个字提到「连不上显示器」。
pub fn spectacle_fail_msg(code : Int32, why : String) -> String {
  if why == "" {
    "spectacle 退出码 \{code}"
  } else {
    "spectacle 退出码 \{code}：\{why}"
  }
}

///|
/// 读一个文件的尾部当失败原因。
///
/// 读不到就当没有原因：这条信息是「顺便带一句」，不值得让采集分支报错。

///|
/// 从 journal 里按 pid 捞这个进程写下的最后几行。
///
/// 为什么不是 stderr：spectacle 崩的时候 stdout 和 stderr 都是 0 字节
/// （实测），Qt 把「could not connect to display」这类话交给 syslog，
/// 再由 journald 收走。只有按 `_PID` 查才拿得到，而按 pid 查要求这个 pid
/// 就是我们自己起的 spectacle（套一层 timeout 就拿不到了）。
///
/// 查不到就返回空串 —— 这条路径本身不该因为「日志系统不可用」而失败。
async fn journal_tail(pid : Int32) -> String {
  let out = @process.collect_stdout("/usr/bin/journalctl", [
    "--user",
    "--no-pager",
    "-o",
    "cat",
    "-n",
    "20",
    "_PID=\{pid}",
  ]) catch {
    _ => return ""
  }
  let (_, bytes) = out
  let text = bytes.text() catch { _ => return "" }
  process_tail(text)
}

///|
/// 失败原因能占多少字符。
///
/// `/health` 的 `err` 和 journal 那一行共用这段文本。太长会把 journal 冲掉
/// （泵每轮都可能写一条），太短又看不出原因 —— 200 字够装下 Qt 那几行
/// `could not connect to display` 加一句 abort，也够装下拼错的参数。

///|
/// spectacle 一次最多等这么久（毫秒）。
///
/// 原来是 `timeout -k 1 3`：3 秒后发 TERM，再不退就 1 秒后 KILL。现在自己
/// 管超时，语义对齐成「等这么久还没退就 TERM，1 秒后 KILL」。等待期间采集
/// 锁是被握着的，所以这个值同时也是「一次抓帧最坏占用多久」。
const SPECTACLE_TIMEOUT_MS : Int32 = 3000

///|
const ERR_TAIL_MAX : Int32 = 200

///|
/// 从子进程的输出里取一段能放进 `/health` 的原因：去空行、去首尾空白、截尾。
///
/// 为什么取**尾部**：进程挂掉的最后一行通常才是真正的死因（Qt 是
/// `Aborted (core dumped)`，前面几行是 xcb 接线失败），头几行经常是噪音。
///
/// 吃 String 而不是 `&@io.Data`：根包没 import `moonbitlang/async/io`，
/// 为了一句错误文案去加一条依赖不划算。解码（`Data::text()`）留在调用处，
/// 这里只做纯字符串处理 —— 也正好让它能直接单测：截断最容易在边界上出错
/// （空输出、只有空白、多字节字符被从中间切开），在真进程上试这些太贵。
pub fn process_tail(text : String) -> String {
  // 先按行去掉空行（Qt 和 timeout 都爱插空行），再把剩下的接起来
  let lines = []
  for line in text.split("\n") {
    let t = line.trim()
    if t != "" {
      lines.push(t)
    }
  }
  let joined = lines.join(" / ")
  if joined.length() <= ERR_TAIL_MAX {
    return joined
  }
  // 截尾而不是截头：留最后那段，前面加省略号表明被切过
  let tail = joined[joined.length() - ERR_TAIL_MAX:]
  "…\{tail}"
}

///|
/// 采集成功记一笔。单独抽出来，采集本身要真跑 spectacle，这层逻辑可以单测。
fn Store::record_ok(self : Store, bytes : Bytes, cap_ms : Int64) -> Unit {
  self.cap_ms = cap_ms
  self.count += 1
  self.err = ""
  // 成功一次就把 PipeWire 的失败计数清零。
  //
  // 这里原来是漏的：计数只加不减，>=3 就永久切到 spectacle。
  // 后果是偶发失败会跨天累积，跑一天几万帧里只要有三次抖动，
  // 抓帧就从 24ms 掉到 700ms，而 /health 只显示 source=spectacle，
  // 看起来像"正常回退"，没人会去查。
  // 启动期更危险：PipeWire::connect 立刻返回不等第一帧，
  // 泵 500ms 一拍，协商超过 1.5 秒就会被判死，一开机就没救了。
  self.pw_state.fails = 0
  self.consec_fails = 0
  // 帧回来了，看门狗的「已经恢复过一次」也归零：下一次真的再停，
  // 它还该有一次重连机会。
  self.dead_rounds = 0
  self.frame = Some({ bytes, ts: @async.now(), })
}

///|
/// 采集失败记一笔，保留失败原因。

///|
/// 连续失败到第几次该往日志里写一行。
///
/// 泵 500ms 一拍，同一个错误会一直重复。只在「错误内容变了」或者
/// 「连续次数是 30 的倍数」时写，既不丢信息，也不会把 journal 刷掉。
const FAIL_LOG_EVERY : Int32 = 30

///|
fn should_log_failure(consec : Int32, err_changed : Bool) -> Bool {
  if err_changed {
    return true
  }
  consec % FAIL_LOG_EVERY == 0
}

///|
fn Store::record_fail(self : Store, msg : String) -> Unit {
  self.fails += 1
  self.consec_fails += 1
  // 失败必须落到日志里。
  //
  // 原来只更新内存字段：服务一直抓不到帧，journal 里却只有启动那两行，
  // 只能靠 /health 才发现，而 /health 也要人主动去问。
  if should_log_failure(self.consec_fails, msg != self.err) {
    eprintln("采集失败（连续 \{self.consec_fails} 次）：\{msg}")
  }
  self.err = msg
}

///|
/// 有人来取图时打点，泵据此判断当前是不是有人在看屏幕。
pub fn Store::mark_request(self : Store) -> Unit {
  self.last_req = @async.now()
}

///|
/// 距离最近一次取图过去了多久（毫秒）。泵用它决定抓帧频率。
pub fn Store::idle_ms(self : Store) -> Int64 {
  if self.last_req == 0L {
    return 1L << 40
  }
  @async.now() - self.last_req
}

///|
pub fn current_uid() -> Int32 {
  @util.current_uid()
}

///|
/// runtime 目录怎么定：给了 XDG_RUNTIME_DIR 就用它，否则 `/run/user/<uid>`。
///
/// 单独抽出来是为了能测：这台机器上 uid 正好是 1000，跟写死的旧值一样，
/// 不换个 uid 试就看不出改没改。
pub fn runtime_dir_from(env : String?, uid : Int32) -> String {
  @util.runtime_dir_with(env, uid)
}

///|
/// 当前进程该用的 runtime 目录。
pub fn default_runtime_dir() -> String {
  @util.runtime_paths().runtime_dir
}

///|
/// 用 PipeWire 的常驻流取帧：把最新原始帧落盘，再用 moonimage 转成 JPEG。

///|
/// 清掉原始帧缓存：记录和磁盘上的文件一起清。
///
/// 降级的两条路都必须清。一是内存：一帧 BGRA 8MB，降级之后 `pw_raw()` 因为
/// `src` 已经不是推模式而不再返回它们，文件既没人读也没人删。二是正确性：
/// 重连成功到下一次抓帧之间（默认 1.5 秒）要是记录还在，`?w=` 那种请求会拿
/// 故障前那帧去缩放，而 `/snapshot.jpg` 已经是新画面 —— 同一个 URL 的两个
/// 变体差了一个时刻，看图的人只会以为自己的参数错了。
async fn Store::clear_raw(self : Store) -> Unit {
  match self.pw_state.raw_frame {
    Some((path, _, _)) => remove_quietly(path)
    None => ()
  }
  match self.pw_state.raw_prev {
    Some(path) => remove_quietly(path)
    None => ()
  }
  self.pw_state.raw_frame = None
  self.pw_state.raw_prev = None
}

///|
/// 从推模式降级到拉模式：所有收尾一次做完，返回降到的那个来源。
///
/// 断流这一步不能省：不断的话那条 screencast 会话一直被我们占着，
/// 而 `src` 已经是拉模式，`portal_bg` 过一会儿还会再申请一个 node，
/// 于是两个助手各起一条流。这个后果写在最早的 `fall_back` 注释里，
/// 但 `pw_failed` 那条降级路一直没跟上。
///
/// 只做状态收尾 + 一行日志，不记失败：记失败的口径两条路不一样（一条是
/// 「连续失败三次」，一条是「看门狗判死且救不回来」），混进来会写出两条
/// 互相矛盾的原因。
async fn Store::demote(self : Store, why : String) -> FrameSource {
  let next = self.pull_source()
  self.src = next
  self.pw_state.fails = 0
  self.dead_rounds = 0
  self.pw_state.stream.disconnect()
  self.clear_raw()
  eprintln("PipeWire 降级到 \{next.label()}：\{why}")
  next
}

///|
/// PipeWire 取帧失败：**连续** 3 次才切回 spectacle。
///
/// 「连续」靠 `record_ok` 里清零 `pw_fails` 来保证，别把那一行删了，
/// 删了就退化成「累计」，偶发抖动也能把快路径永久打掉。
async fn Store::pw_failed(self : Store, why : String) -> Unit {
  self.pw_state.fails = self.pw_state.fails + 1
  if self.pw_state.fails >= 3 {
    // 降级的收尾走 `demote`，和看门狗那条路共用一份实现。
    // 原来这里只改 `src`：流还攥着（那条 screencast 会话一直被占着，
    // `portal_bg` 过一会儿再申请还会各起一个助手），原始帧也留着
    // （`?w=` 请求会拿故障前那帧去缩放）。两条降级路径迟早再分叉。
    let _ = self.demote("连续失败 \{self.pw_state.fails} 次：\{why}")
  }
  self.record_fail(why)
}

///|
async fn Store::capture_pipewire(self : Store, t0 : Int64) -> Unit {
  // 每帧一个独立文件：请求方读的时候，泵可能已经在写下一帧了，
  // 共用一个路径就会读到错位的内容。
  self.pw_state.raw_seq += 1
  let raw = "\{self.shot}.\{self.pw_state.raw_seq}.bgra"
  // 尺寸和像素必须来自同一帧，所以用一次调用同时取。
  //
  // 原来是 size() + save_frame() 两次独立调用，中间隔着一次完整落盘
  // （8MB 写）。桌面在这段时间改分辨率（切缩放倍率、拔插外接屏），
  // 第二次拿到的就是「旧尺寸配新像素」，解码按错的尺寸走，
  // 产出花屏，或者直接读越界。改成一次调用后由 C 侧在同一把锁里
  // 读完尺寸再写像素，两者必然一致。
  let (wrote, w, h) = self.pw_state.stream.save_frame_consistent(raw)
  if w <= 0 || h <= 0 {
    self.pw_failed("PipeWire 还没协商出画面格式")
    return
  }
  // 写入长度必须正好是 w*h*4：磁盘满、quota 打满、tmpfs 被吃光时
  // 会返回一个正数的「部分写入量」，当成成功就会去解一个截断的文件。
  let expect = w * h * 4
  if wrote != expect {
    self.pw_failed("PipeWire 帧写入不完整（\{wrote}/\{expect} 字节）")
    return
  }
  // 用自带的 moonimage 转码：
  // 实测 19ms vs 53ms，而且不再依赖外部程序。
  // 先记下「这一帧在哪、多大」，再去编码。
  // 编码和后续请求都只看这个三元组，不再碰 C 侧的实时状态。
  // 轮转：删上上帧，保留上一帧。
  //
  // 删上一帧是不行的，可能有请求刚拿到它的路径、正要读，
  // 文件就没了。留一帧的余量足够：请求拿到路径到读完只有几毫秒，
  // 而泵最快 500ms 才换一次帧。
  match self.pw_state.raw_prev {
    Some(old) => remove_quietly(old)
    None => ()
  }
  self.pw_state.raw_prev = match self.pw_state.raw_frame {
    Some((p, _, _)) => Some(p)
    None => None
  }
  self.pw_state.raw_frame = Some((raw, w, h))
  // JPEG 也走「临时文件 + 换名」。这条路径上 `self.shot` 照样会被请求侧读到：
  // 推模式刚连上、还没抓过第一帧时 `pw_raw()` 是 None，请求就退回去读它。
  let jpg = self.shot_tmp()
  if !@image.bgra_to_jpeg(raw, w, h, 0, JPEG_QUALITY, jpg) {
    // 转码失败时可能已经建了个空文件（同 `read_result` 里的注释）
    remove_quietly(jpg)
    self.pw_failed("moonimage 转码失败")
    return
  }
  if !self.publish_shot(jpg) {
    return
  }
  let data = try {
    let f = @fs.open(self.shot, mode=ReadOnly)
    let b = f.read_all().binary()
    f.close()
    b
  } catch {
    err => {
      // 这里不能用 pw_failed：这一轮走的是 spectacle，根本没碰 PipeWire。
      // 旧代码会污染 PipeWire 的失败计数，连累它被误判降级，
      // 日志还会打「PipeWire 连续失败…回落到 spectacle」，把排障带偏。
      self.record_fail("读帧文件失败: \{err}")
      return
    }
  }
  self.record_ok(data, @async.now() - t0)
}

///|
/// 请求驱动的取帧：比 `ensure` 多一道频率上限。
///
/// 限速判定在 `ensure_frame` 的锁内做，这里只负责声明「我是请求侧」。
/// 后台泵走 `ensure`，不受这个限制：泵的节奏由 `--pump` 控制，是运维
/// 自己定的，不该被请求侧的策略改掉。
pub async fn Store::ensure_request(self : Store, max_age_ms : Int64) -> Unit {
  self.ensure_frame(max_age_ms, throttle=true)
}

///|
/// 当前实际使用的取帧来源，供 /health 展示。
pub fn Store::source(self : Store) -> String {
  self.src.label()
}

///|
/// 当前来源是不是推模式。泵只问这一句，不对 PipeWire 写特例。
pub fn Store::push_source(self : Store) -> Bool {
  self.src.is_push()
}

///|
/// 常驻流真正送来的帧序号。
///
/// 看门狗用它算帧龄：流死了之后序号就不再变，而 JPEG 那一侧
/// 仍然能「成功」地从旧缓冲里再编一帧出来（见 `StreamClock`）。
pub fn Store::stream_seq(self : Store) -> Int64 {
  if self.src is Pipewire {
    self.pw_state.stream.seq()
  } else {
    0L
  }
}

///|
/// 流自己报告的状态（`enum pw_stream_state` 的整数值）。
///
/// 不是推模式时没有流可问，报 0（未连接）：把上一条死流的残留状态报给
/// `/health`，只会让人以为还有条流在。
pub fn Store::stream_state(self : Store) -> Int32 {
  if self.src is Pipewire {
    self.pw_state.stream.state()
  } else {
    0
  }
}

///|
/// 当初给 PipeWire 的 node id；没连过返回 0。
///
/// 和 `stream_state` 一起看才有意义：状态是 streaming、node 却不是 portal
/// 给的那个，说明画面来自别的源 —— 那种情况下 `seq` 涨了也白涨。
pub fn Store::target_node(self : Store) -> Int32 {
  self.pw_state.stream.target_node()
}

///|
/// 后台 portal 监督循环每一轮该做什么。
pub enum PortalStep {
  /// 流还在，等下一轮再看
  Watch
  /// 流没了（从没连上，或者降级了），去重新申请一个 node
  Reacquire
}

///|
/// 降级之后必须继续去申请。
///
/// 「连上过一次就退出循环」是原来的 bug：会话过期或 KWin 重启之后
/// `pw` 掉回 false，可循环已经结束了，服务就永久停在 spectacle 慢路径上。
/// `/health` 还显示 `source=spectacle`，看着像「正常回退」，实际再也不会好。
pub fn portal_step(pipewire_on : Bool) -> PortalStep {
  if pipewire_on {
    Watch
  } else {
    Reacquire
  }
}

///|
/// portal 拿到 node 之后切到 PipeWire 取帧。
///
/// 连之前先断开旧的：`pw_shim` 里「已经在跑就直接返回 0」的分支会拿上一个
/// 可能已经死掉的流假装成功，调用方以为恢复了，实际上还是没帧。
pub fn Store::enable_pipewire(self : Store, node : Int32) -> Bool {
  self.pw_state.stream.disconnect()
  if self.pw_state.stream.connect(node) != 0 {
    eprintln("PipeWire 启动失败，继续用 \{self.src.label()}")
    return false
  }
  self.src = Pipewire
  self.pw_state.fails = 0
  self.clear_pull_failures()
  eprintln("已切到 PipeWire 取帧，node=\{node}")
  true
}

///|
/// 清掉拉模式留下的失败状态（比如熄屏期间 spectacle 的报错）。
///
/// 不清的话切回 PipeWire 之后 pump 不再调 `record_ok`，`/health` 会一直留着
/// 旧的 `fails_consecutive > 0`，托盘就那样一直亮红灯。
///
/// 单独拆出来是为了能被直接断言：`enable_pipewire` 要先真的连上流才走到这一步，
/// 而 CI 机器上没有 PipeWire 守护进程，测不了那条成功路径。
fn Store::clear_pull_failures(self : Store) -> Unit {
  self.consec_fails = 0
  self.err = ""
  self.dead_rounds = 0
}

///|
pub fn Store::pipewire_on(self : Store) -> Bool {
  self.src is Pipewire
}

///|
/// 看门狗这一轮干了什么。日志和测试看它。
pub enum WatchdogOutcome {
  /// 流还在出帧，不用动
  Quiet
  /// 判定流死了，重连成功，仍在推模式
  Recovered
  /// 判定流死了，救不回来（或者已经救过一次还是没帧），退回拉模式
  FellBack
}

///|
/// 推模式来源的看门狗：帧停了就恢复，恢复不成退回拉模式。
///
/// 线上那次「只产出 1 帧、`/health` 一直 ok: true、fails: 0、err 空」，
/// 根子就在推模式下泵只会 `sleep(1000); continue`：没人看流还在不在，
/// 流悄悄死掉也不产生任何一次「采集失败」，看板一片绿。
///
/// `recover` 由调用方注入：清 portal 缓存、重新要 node、重连流都要碰文件、
/// 进程和设备，判定和记账留在这里才好单测。返回 `Some(node)` 表示重连成功，
/// `None` 表示没救回来。
///
/// `since_streaming_ms` 是「距上一次确认流在 streaming 过了多久」，由泵那一侧
/// 用 `StreamStateClock` 算好送进来：判定要的是持续时间，而 shim 只给瞬时状态。
pub async fn Store::watchdog(
  self : Store,
  frame_age_ms : Int64,
  since_streaming_ms : Int64,
  recover : async () -> Int32?,
) -> WatchdogOutcome {
  let stream_state = self.stream_state()
  match
    judge_frame_flow(
      self.src,
      frame_age_ms,
      PUSH_STALE_MS,
      stream_state,
      since_streaming_ms,
    ) {
    Flowing => {
      self.dead_rounds = 0
      Quiet
    }
    Stalled => {
      let why = stall_reason(
        frame_age_ms,
        PUSH_STALE_MS,
        stream_state,
        since_streaming_ms,
      )
      if self.dead_rounds > 0 {
        // 上一轮已经重连过一次，帧还是没来：别再重连，直接退回拉模式。
        // `connect` 是立刻返回的，重连成功不代表新流会出帧；
        // 反复重连只会让「流死了」变成一条安静的自转，画面照样不动。
        self.fall_back(why)
        return FellBack
      }
      self.dead_rounds = 1
      match recover() {
        Some(node) => {
          // 恢复成功不是一次失败：只记日志，不计失败、不写 err。
          //
          // 原来这里走的是 `record_fail`，于是每次成功重连都让 `/health`
          // 报一次 ok: false、fails 也涨 1 —— 一次「修好了」被记成「又坏了
          // 一次」，看板一片红而画面其实是好的。真没修好的情况不用在这里
          // 记：下一轮还是没帧，会走 `fall_back` 那条路，那里记的是真失败。
          eprintln("PipeWire \{why}，已重连 node=\{node}")
          Recovered
        }
        None => {
          self.fall_back(why)
          FellBack
        }
      }
    }
  }
}

///|
/// 推模式救不回来：退回拉模式来源，并把原因记到 `/health` 的 err 里。
///
/// 这一步必须留痕。线上那次流死了之后 `/health` 一直说 ok、err 是空的，
/// 谁也不知道它死过；退回也不写原因的话，看到的只是「来源变成 spectacle」，
/// 看起来像一次正常回退。
///
/// `why` 是判定给出的原因（`stall_reason`）：停帧和「流状态不对」是两回事，
/// 都写成「没有新帧」会把排障的人引到帧龄上去。
///
/// 断流、清原始帧在 `demote` 里，和 `pw_failed` 那条降级路共用。
async fn Store::fall_back(self : Store, why : String) -> Unit {
  let next = self.demote(why)
  self.record_fail(
    "PipeWire \{why}，恢复没成功，已退回 \{next.label()} 取帧",
  )
}

///|
/// 退回时该用哪个拉模式来源。
///
/// 有假帧源就用假帧源：测试环境里绝不能因为「退回」把真实的 spectacle 拉起来。
fn Store::pull_source(self : Store) -> FrameSource {
  if self.fake is Some(_) {
    Fake
  } else {
    Spectacle
  }
}

///|
/// 恢复动作最多等这么久。
///
/// `acquire_portal_node` 最坏会等上两分钟（等 autostart 助手重写 node）。
/// 看门狗等它的时候泵是停着的，画面就跟着死那么久 —— 那等于没有退回。
/// 超时按「恢复失败」处理，直接退回拉模式；portal 那边过一会儿还会自己
/// 再申请一次，路不会堵死。
const RECOVER_TIMEOUT_MS : Int32 = 10000

///|
/// 推模式的流判定死了之后的重连：重新要一个 portal node、连上流。
///
/// 不能先删 `portal.node` 再要：删的那一瞬间助手可能正好写进新 node，
/// 就被我们删掉了（它以为已经写完，不会再写第二次），于是这次恢复白等一场。
/// 改成给 `acquire_portal_node` 打 force：跳过缓存，只认这一轮之后新写出来的
/// node，文件本身不动。
pub async fn Store::recover_push_stream(self : Store, dir : String) -> Int32? {
  // 0 不是合法的 pipewire node，拿它当「这次没拿到」的标记
  let got = @async.with_timeout_opt(RECOVER_TIMEOUT_MS, async fn() {
    match acquire_portal_node(dir, force=true) {
      Some(node) => node
      None => 0
    }
  })
  match got {
    Some(node) =>
      if node > 0 && self.enable_pipewire(node) {
        Some(node)
      } else {
        None
      }
    None => None
  }
}

///|
/// 光标坐标文件的位置。由 `screen-kacha-cursor` 写，这里只读。
/// 用 runtime 目录：重启就清掉，本来就是瞬时状态。
pub fn Store::cursor_pos_path(self : Store) -> String {
  let _ = self
  let paths = @util.runtime_paths()
  "\{paths.app_runtime_dir}/cursor.pos"
}

///|
/// PipeWire 原始帧（BGRA）的路径和尺寸。
///
/// 缩放请求可以直接从原始像素重新编码，省掉「先编码成 JPEG、
/// 再解码回来缩放」这一来一回。
pub fn Store::pw_raw(self : Store) -> (String, Int32, Int32)? {
  if !(self.src is Pipewire) {
    return None
  }
  // 用抓帧时记下的尺寸，不要再现场问 C 侧。
  //
  // 现场问的话，拿到的可能是「下一帧」的尺寸，而文件里躺的是上一帧的
  // 像素，改分辨率的那一瞬间就会按错的尺寸去解，出花屏。
  // 尺寸和像素必须在同一时刻确定下来，这里就是那个「同一时刻」的结果。
  match self.pw_state.raw_frame {
    Some((path, w, h)) => if w > 0 && h > 0 { Some((path, w, h)) } else { None }
    None => None
  }
}

///|
/// 帧目录上的实例锁。返回是否拿到。
///
/// 拿到锁说明本机没有别的 screen-kacha 在跑；拿不到就该干净退出，
/// 而不是换个端口再起一份去抢同一份帧目录。见 pid_stub.c 里的注释。
pub fn acquire_instance_lock(dir : String) -> Bool {
  lock_instance(@util.cstr(dir)) == 1
}

///|
#borrow(dir)
extern "c" fn lock_instance(dir : Bytes) -> Int32 = "moonbit_instance_lock"
