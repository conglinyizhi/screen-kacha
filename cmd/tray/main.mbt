///|
#borrow(cmd)
extern "c" fn run_shell(cmd : Bytes) -> Int32 = "moonbit_screen_kacha_run"

///|
#borrow(cmd, buf)
extern "c" fn capture_shell(cmd : Bytes, buf : Bytes, len : Int32) -> Int32 = "moonbit_screen_kacha_capture"

///|
extern "c" fn exit_now(code : Int32) -> Unit = "moonbit_screen_kacha_exit"

///|
/// 挂上 SIGTERM/SIGINT 的处理：只置标志，真正的收摊交给事件循环。
extern "c" fn watch_stop() = "moonbit_screen_kacha_watch_stop"

///|
/// 收到过 SIGTERM/SIGINT 吗。
extern "c" fn should_stop() -> Int32 = "moonbit_screen_kacha_should_stop"

///|
extern "c" fn sleep_ms(ms : Int32) -> Unit = "moonbit_screen_kacha_sleep_ms"

///|
#borrow(url)
extern "c" fn open_url_raw(url : Bytes) -> Int32 = "moonbit_screen_kacha_open_url"

///|
#borrow(path, buf)
extern "c" fn read_file_raw(path : Bytes, buf : Bytes, cap : Int32) -> Int32 = "moonbit_screen_kacha_read_file"

///|
#borrow(path, buf)
extern "c" fn http_get_raw(
  port : Int32,
  path : Bytes,
  buf : Bytes,
  cap : Int32,
) -> Int32 = "moonbit_screen_kacha_http_get"

///|
#borrow(buf)
extern "c" fn sibling_exe_raw(buf : Bytes, cap : Int32) -> Int32 = "moonbit_screen_kacha_sibling_exe"

///|
#borrow(exe)
extern "c" fn spawn_service_raw(exe : Bytes, port : Int32) -> Int32 = "moonbit_screen_kacha_spawn_service"

///|
extern "c" fn stop_service_raw() -> Int32 = "moonbit_screen_kacha_stop_service"

///|
extern "c" fn service_alive_raw() -> Int32 = "moonbit_screen_kacha_service_alive"

///|
fn sibling_service_exe() -> String? {
  let buf = Bytes::makei(4096, fn(_) { 0 })
  let n = sibling_exe_raw(buf, 4096)
  if n <= 0 {
    return None
  }
  Some(@utf8.decode_lossy(buf[0:n]))
}

///|
fn start_child_service(port : Int32) -> Bool {
  match sibling_service_exe() {
    Some(exe) => spawn_service_raw(@util.cstr(exe), port) > 0
    None => false
  }
}

///|
fn stop_child_service() -> Unit {
  stop_service_raw() |> ignore
}

///|
fn child_service_alive() -> Bool {
  service_alive_raw() != 0
}

///|
fn open_url(url : String) -> Unit {
  open_url_raw(@util.cstr(url)) |> ignore
}

///|
fn http_get(port : Int32, path : String, limit : Int32) -> String {
  let buf = Bytes::makei(limit + 1, fn(_) { 0 })
  let n = http_get_raw(port, @util.cstr(path), buf, limit + 1)
  if n <= 0 {
    return ""
  }
  @utf8.decode_lossy(buf[0:n])
}

///|
/// 写配置文件。同步调用，托盘菜单里用。
///
/// 走 `@util` 的原子写：主服务随时可能在读这个文件，读到半截会让
/// `parse_access` 退回默认值（默认放开局域网）。托盘是同步的单线程循环，
/// 调不了 MoonBit 的 async `@fs`，所以那份实现在 moonutil 的 C stub 里 ——
/// 和主服务、portal 用的是同一份，不再各写一套。
fn write_file(path : String, data : String) -> Bool {
  @util.write_atomic_text(path, data) == 0
}

///|
fn sh(cmd : String) -> Unit {
  run_shell(@util.cstr(cmd)) |> ignore
}

///|
fn capture(cmd : String, limit : Int32) -> String {
  let buf = Bytes::makei(limit + 1, fn(_) { 0 })
  let n = capture_shell(@util.cstr(cmd), buf, limit + 1)
  if n <= 0 {
    return ""
  }
  @utf8.decode_lossy(buf[0:n])
}

///|
/// flag 型参数有没有被点上。
fn flag_on(m : @argparse.Matches, name : String) -> Bool {
  m.flags.get(name) == Some(true)
}

///|
/// 服务实际在听的端口。
///
/// 端口被占时服务会往上挪，挪完把实际端口写进状态目录；托盘要是死认 unit 里
/// 写的那一个号，就会一直显示「服务没响应」，而服务其实好好跑在隔壁端口上。
/// 只在启动时读一次：服务换端口一般发生在它重启的时候，那时托盘通常也跟着重启。
fn port_file_path_with(xdg : String?, home : String?) -> String? {
  match @util.state_dir_with(xdg, home) {
    Some(dir) => Some("\{dir}/port")
    None => None
  }
}

///|
fn resolve_port(configured : Int32) -> Int32 {
  let path = match
    port_file_path_with(
      @env.get_env_var("XDG_STATE_HOME"),
      @env.get_env_var("HOME"),
    ) {
    Some(p) => p
    None => return configured
  }
  match capture_whole(path) {
    Some(t) => {
      let p = @util.parse_int(t.trim(), 0)
      if p > 0 && p <= 65535 {
        p
      } else {
        configured
      }
    }
    None => configured
  }
}

///|
/// 查一次健康状态，同时更新图标和悬停文案。
/// 返回本次实际传给托盘的图标参数（用于去重，避免每次轮询重复加载文件）。
fn poll_icon(
  t : @systray.Tray,
  port : Int32,
  last_icon : String,
  icon_map : Map[String, String],
) -> String {
  let body = http_get(port, "/health", 2048)
  let st = judge_health(parse_health(body))
  let _ = t.set_tooltip(st.title)
  let icon_arg = resolve_tray_icon_arg(st.icon, icon_map)
  if icon_arg != last_icon {
    let _ = t.set_icon(Some(icon_arg))
  }
  icon_arg
}

///|
/// 访问控制配置文件路径。和服务共用同一份实现，避免两边算到不同路径。
fn access_path() -> String {
  @util.access_conf_path()
}

///|
/// 解析布尔值。大小写不敏感，跟服务端的 `parse_flag_value` 同一套规则。
fn flag_value(v : String) -> Bool {
  @util.parse_flag(v)
}

///|
fn read_flag(text : String, key : String, dflt : Bool) -> Bool {
  for line in text.split("\n") {
    let s : String = line.trim().to_owned()
    if s.has_prefix("#") {
      continue
    }
    match s.find("=") {
      None => ()
      Some(eq) =>
        if s[:eq].trim().to_owned() == key {
          return flag_value(s[eq + 1:].trim().to_owned())
        }
    }
  }
  dflt
}

///|
/// 读当前访问策略：返回 (局域网放行, 公网放行, 100.64/10 也算局域网)。
///
/// 上限放到 64KB 且要求读满：原来是 4096，配置一旦超过就会被截断，
/// 后半个文件里的真实值读不到，`read_flag` 只能退回默认值，
/// 然后 `write_access` 拿这个默认值把用户的配置覆盖掉，
/// 等于「点一次菜单，设置被静默重置」。
fn read_access() -> (Bool, Bool, Bool) {
  let text = capture_whole(access_path())
  match text {
    Some(t) =>
      // 老配置的 local_only 要跟服务端一样认：true 就是「仅本机」。
      // 否则托盘显示「放行局域网」，实际只放行本机，用户从界面上推不出
      // 「现在谁能看我的屏幕」。
      if read_flag(t, "local_only", false) {
        (false, false, false)
      } else {
        (
          read_flag(t, "allow_lan", true),
          read_flag(t, "allow_public", false),
          read_flag(t, "allow_cgnat", false),
        )
      }
    // 读不出来（不存在 / 太大 / 权限）就当作默认，但绝不用它去覆盖
    None => (true, false, false)
  }
}

///|
/// 把整个文件读进来。读不全返回 None，宁可不改，也不拿半截内容去写。
fn capture_whole(path : String) -> String? {
  let limit = 65536
  let buf = Bytes::makei(limit + 1, fn(_) { 0 })
  let n = read_file_raw(@util.cstr(path), buf, limit + 1)
  if n < 0 {
    return None
  }
  if n == 0 {
    return Some("")
  }
  Some(@utf8.decode_lossy(buf[0:n]))
}

///|
/// 把两档开关写回配置并重启服务让它生效。失败返回 false。
fn write_access(lan : Bool, public : Bool, cgnat : Bool) -> Bool {
  // 只改这两行，别的一律原样保留。
  //
  // 原来是整文件重写（只留三行）：用户手写的注释、`allow` 名单
  // 全都会在一次点击里消失。那个 `allow` 名单是有用的配置，不是垃圾。
  let old = capture_whole(access_path())
  let body = rewrite_flags(old, lan, public, cgnat)
  if !write_file(access_path(), body) {
    return false
  }
  // 服务重启失败时，配置文件里已经是新值了，勾选却被回滚，
  // 两边相反，下次服务重启又突然生效。这里把写入也退回去。
  if !restart_service(resolve_port(8930)) {
    match old {
      Some(t) => {
        let _ = write_file(access_path(), t)
      }
      None => ()
    }
    return false
  }
  true
}

///|
/// 取一行配置的 key（`=` 左边，去掉空白）。空行和注释返回 None。
///
/// 服务端的 `access.mbt` 里有一份同样的 `config_line_key`。这里没有共用是
/// 有意的：托盘不链接根包，引进来会把 pipewire / jpeg / webp / png 的链接参数
/// 一起拖进这个只做 SNI 的小程序。两份实现都很小，改的时候要一起改。
fn config_key(line : String) -> String? {
  let s : String = line.trim().to_owned()
  if s == "" || s.has_prefix("#") {
    return None
  }
  match s.find("=") {
    None => None
    Some(eq) => Some(s[:eq].trim().to_owned())
  }
}

///|
fn rewrite_flags(
  old : String?,
  lan : Bool,
  public : Bool,
  cgnat : Bool,
) -> String {
  let sb = StringBuilder()
  let src = match old {
    Some(t) => t
    None => ""
  }
  let mut seen_lan = false
  let mut seen_public = false
  let mut seen_cgnat = false
  for line in src.split("\n") {
    let s : String = line.to_owned()
    // 按完整 key 比对，不用前缀。未知键（`allow_lan_next` 之类）原样留着，
    // 服务端只认 key 完全相等的行，改写了反而让两边理解不一致。
    let key = match config_key(s) {
      Some(k) => k
      None => ""
    }
    if key == "allow_lan" {
      sb.write_string("allow_lan = \{lan}\n")
      seen_lan = true
    } else if key == "allow_public" {
      sb.write_string("allow_public = \{public}\n")
      seen_public = true
    } else if key == "allow_cgnat" {
      sb.write_string("allow_cgnat = \{cgnat}\n")
      seen_cgnat = true
    } else if s != "" {
      sb.write_string("\{s}\n")
    }
  }
  if !seen_lan {
    sb.write_string("allow_lan = \{lan}\n")
  }
  if !seen_public {
    sb.write_string("allow_public = \{public}\n")
  }
  if !seen_cgnat {
    sb.write_string("allow_cgnat = \{cgnat}\n")
  }
  sb.to_string()
}

///|
/// 服务与托盘是否都开机启动。
fn boot_enabled() -> Bool {
  if !@util.is_linux() {
    match
      @autolaunch.new(
        "screen-kacha",
        identifier="io.github.conglinyizhi.screenkacha",
      ) {
      Ok(launcher) =>
        match launcher.is_enabled() {
          Ok(on) => on
          Err(_) => false
        }
      Err(_) => false
    }
  } else {
    let out = capture(
      "systemctl --user is-enabled screen-kacha.service screen-kacha-tray.service 2>/dev/null | grep -c enabled",
      64,
    )
    @util.parse_int(out.trim(), 0) >= 2
  }
}

///|
/// 开/关开机启动。失败返回 false。
fn set_boot(on : Bool) -> Bool {
  if !@util.is_linux() {
    match
      @autolaunch.new(
        "screen-kacha",
        identifier="io.github.conglinyizhi.screenkacha",
      ) {
      Ok(launcher) => {
        let res = if on { launcher.enable() } else { launcher.disable() }
        match res {
          Ok(_) => true
          Err(_) => false
        }
      }
      Err(_) => false
    }
  } else {
    let verb = if on { "enable" } else { "disable" }
    run_status(
      "systemctl --user \{verb} screen-kacha.service screen-kacha-tray.service",
    ) ==
    0
  }
}

///|
/// 重启服务。失败返回 false。
fn restart_service(port : Int32) -> Bool {
  if !@util.is_linux() {
    stop_child_service()
    return start_child_service(port)
  }
  run_status("systemctl --user restart screen-kacha.service") == 0
}

///|
/// 重新走一遍屏幕共享授权。
///
/// 用在哪：portal 的授权框里选错了屏幕，或者想换一块虚拟屏幕。portal 会把上次
/// 的选择记成 restore token，不清掉它就永远不会再问 —— 所以顺序是
/// 「清 token 和 node → 停掉助手壳 → 重新拉起壳 → 重启服务」。
///
/// 助手必须由 autostart 那个壳拉起，并且和托盘脱钩（setsid）：跟着托盘一起死
/// 的话，屏幕共享会先断一次。
fn reauthorize_portal() -> Bool {
  let dir = match @util.state_dir() {
    Some(d) => d
    None => return false
  }
  // restore token 不清，portal 照着上次的选择静默恢复，不会弹框
  sh("rm -f '\{dir}/portal.token' '\{dir}/portal.node' 2>/dev/null")
  // 壳和助手一起停。只停助手的话，壳会立刻把它拉回来，等于没停
  sh(
    "pkill -f '[s]creen-kacha-portal-loop' 2>/dev/null; pkill -f '[s]creen-kacha-portal' 2>/dev/null",
  )
  // 重新拉起自启那个壳。setsid：别跟着托盘的进程组一起收到信号
  let bin = match @env.get_env_var("HOME") {
    Some(h) => "\{h}/.local/bin"
    None => "/usr/local/bin"
  }
  sh("setsid '\{bin}/screen-kacha-portal-loop' >/dev/null 2>&1 &")
  restart_service(resolve_port(8930))
}

///|
/// `plasmanotifyrc` 里那条开关的定位参数。读和写共用一份，免得两边写歪一处。
///
/// `[DoNotDisturb] WhenScreenSharing` 是 Plasma 自己的设置：共享屏幕时自动进
/// 勿扰模式。它不是这个项目开的 —— portal 每建一个 ScreenCast 会话就会挂一个
/// 通知抑制（理由写的是「Screen sharing in progress」），Plasma 那边读的正是这一项。
const PLASMA_DND_KEY : String = "--file plasmanotifyrc --group DoNotDisturb --key WhenScreenSharing"

///|
/// 解析 `kreadconfig6` 的输出：认 `true` / `false`，大小写和首尾空白都不计较。
///
/// 其余一律 `None`：空串（命令不存在、key 缺失、kreadconfig6 没装）、命令报错时
/// 混进来的东西、被手改成 `yes` 之类的怪值。判 `None` 的调用方按 Plasma 的默认值
/// 处理，不去猜「大概是想开吧」。
fn parse_plasma_flag(raw : String) -> Bool? {
  let s = raw.trim().to_owned().to_lower()
  if s == "true" {
    Some(true)
  } else if s == "false" {
    Some(false)
  } else {
    None
  }
}

///|
/// 解析结果 + 读不到时的策略：按 Plasma 的默认值 `true` 处理。
///
/// 意思是菜单里不勾：不勾代表「没动过 Plasma 的设置」，不是「已经确认勿扰关掉了」。
/// 非 KDE 机器上读不到，也不该显示成「我已经帮你关掉了」。
fn dnd_value_or_default(raw : String) -> Bool {
  match parse_plasma_flag(raw) {
    Some(v) => v
    None => true
  }
}

///|
/// 共享屏幕时 Plasma 会不会自动进勿扰。托盘启动时读一次。
fn dnd_on_screen_share() -> Bool {
  dnd_value_or_default(
    capture("kreadconfig6 \{PLASMA_DND_KEY} --default true", 64),
  )
}

///|
/// 把「共享屏幕时是否自动进勿扰」写进 `plasmanotifyrc`。成功返回 true。
///
/// 参数是 Plasma 那一边的值（true = 共享屏幕时进勿扰），菜单里勾的是它的反面。
fn write_dnd_on_screen_share(plasma_value : Bool) -> Bool {
  let v = if plasma_value { "true" } else { "false" }
  run_status("kwriteconfig6 \{PLASMA_DND_KEY} \{v}") == 0
}

///|
/// 改完配置后让 portal 重建 ScreenCast 会话。
///
/// 这一项只在 portal **新建会话**时读一次，已经连着的会话照旧用旧设置 ——
/// 所以写完文件什么都不做的话，桌面上一点变化都没有，用户只会觉得开关没生效。
///
/// 只杀助手（`screen-kacha-portal --out`），不杀 loop、不动那个 autostart 的
/// systemd unit：
/// - loop 就是「助手没了就重连」的那一层。杀了它，得等会话或 systemd 把它拉回来，
///   中间反而空一段没人管的窗口；
/// - 那个 unit 的名字里带着 systemd 的转义（路径里的 `-` 被编码成 `\x2d`），按名字去
///   stop/start 容易碰错东西，而且被 stop 之后不一定自己回来。
///
/// 助手由 loop 在十几秒内重新拉起，新会话就会重读配置。代价是这十几秒里截图会断。
fn restart_portal_session() -> Unit {
  sh("pkill -f '[s]creen-kacha-portal --out' 2>/dev/null")
}

///|
/// 菜单点「退出」时要做的全部事情：本地收摊，然后让 systemd 把两个 unit 停掉。
///
/// 为什么不能只 `exit_now(0)`：两个 unit 都是 `Restart=always`
/// （`scripts/check-units.sh` 强制要求，不许去掉），进程退出对 systemd 来说
/// 就是「该重启」——3 秒后原样拉回来，用户眼里就是点了没反应。journal 里那对
/// 「托盘退出 → 3 秒后 Scheduled restart job」就是这么来的。所以先把 systemd
/// 那两个 unit 停掉，退出才是真的退出，直到下次登录。
///
/// 顺序有讲究：
/// 1. 光标跟踪先收。本地的东西本地收干净，别指望后面还会有人来收。
/// 2. 先停服务，再停托盘。服务是另一个进程，同步等它真停下来；反过来的话
///    托盘先没了，就没人再管这个服务了。
/// 3. 停托盘自己这一条必须 `--no-block`。同步版本的 stop 是「等这个 unit
///    停完再返回」，而这个 unit 就是我自己：systemctl 在等我们退出、我们在等
///    systemctl 返回，两边互相等，直到 TimeoutStopSec（默认 90 秒）才解开。
///    `--no-block` 把任务交给 systemd 就返回，SIGTERM 由 systemd 随后发过来。
///
/// 手搓运行（没装这两个 unit）时 stop 会返回非零：那是正常的，记一行就继续
/// 退出。不弹窗、不拦人 —— 用户本来就没用 systemd 起它，没什么可停的。
///
/// 反例在下面 `watch_stop` 那段：SIGTERM 那条路绝不能碰这两个 unit。
fn quit_and_stop_units() -> Unit {
  cursor_tracking_off()
  remove_tray_owner()
  let svc = run_status("systemctl --user stop screen-kacha.service")
  if svc != 0 {
    eprintln(
      "停 screen-kacha.service 失败（退出码 \{svc}），照常退出托盘",
    )
  }
  let tray = run_status(
    "systemctl --user stop --no-block screen-kacha-tray.service",
  )
  if tray != 0 {
    eprintln(
      "停 screen-kacha-tray.service 失败（退出码 \{tray}），照常退出托盘",
    )
  }
}

///|
fn main raise {
  let cmd = @argparse.Command(
    "screen-kacha-tray",
    about="screen-kacha 托盘",
    options=[
      @argparse.OptionArg("port", about="服务端口", default_values=["8930"]),
    ],
    flags=[
      @argparse.FlagArg(
        "cursor-on",
        about="挂上光标跟踪然后退出。不点菜单也能测这条路径",
      ),
      @argparse.FlagArg("cursor-off", about="摘掉光标跟踪然后退出"),
    ],
  )
  let m = cmd.parse()
  let port = resolve_port(@util.parse_int(@util.pick(m, "port", "8930"), 8930))
  // 非 Linux（Win/macOS）采用「王车易位」：托盘启动时如果服务还没跑，拉起同目录下的主服务子进程。
  if !@util.is_linux() && !flag_on(m, "cursor-on") && !flag_on(m, "cursor-off") {
    let probe = http_get(port, "/health", 512)
    if probe == "" {
      let _ = start_child_service(port)
    }
  }
  let helper = match @env.get_env_var("HOME") {
    Some(h) => "\{h}/.local/bin/screen-kacha-cursor"
    None => "screen-kacha-cursor"
  }
  // 两个一次性开关：跑完就退，不进事件循环。用来在没有菜单的情况下
  // 验证挂载/摘除这条路径，出问题时也能直接把结论打出来。
  if flag_on(m, "cursor-on") {
    if cursor_tracking_on(helper) {
      eprintln("cursor tracking: on")
      exit_now(0)
    } else {
      eprintln(
        "cursor tracking: on 失败，日志见 journalctl --user -u screen-kacha-tray",
      )
      exit_now(1)
    }
  }
  if flag_on(m, "cursor-off") {
    cursor_tracking_off()
    eprintln("cursor tracking: off")
    exit_now(0)
  }
  let base = "http://127.0.0.1:\{port}"
  let icon_map = if @util.is_linux() { Map([]) } else { prepare_tray_icons() }
  let init_icon = if @util.is_linux() {
    "video-display"
  } else {
    resolve_tray_icon_arg("screen-kacha-dead", icon_map)
  }
  let t = match
    @systray.create(
      identifier="screen-kacha",
      icon=Some(init_icon),
      tooltip="screen-kacha 屏幕快照",
    ) {
    Ok(tr) => tr
    Err(e) => {
      eprintln("托盘初始化失败：\{e}")
      exit_now(1)
      return
    }
  }
  let (init_lan, init_public, init_cgnat) = read_access()
  let mut lan_on = init_lan
  let mut public_on = init_public
  let mut cgnat_on = init_cgnat
  let mut boot_on = boot_enabled()
  let mut cursor_on = if @util.is_linux() { cursor_pos_fresh() } else { false }
  let has_kwrite = if @util.is_linux() { has("kwriteconfig6") } else { false }
  let mut dnd_off = if @util.is_linux() {
    !dnd_on_screen_share()
  } else {
    false
  }
  let build_menu = fn() -> Array[@systray.TrayMenuItem] {
    let items : Array[@systray.TrayMenuItem] = [
      @systray.TrayMenuItem::normal(id="open", label="打开 :\{port} 页面"),
      @systray.TrayMenuItem::separator(),
      @systray.TrayMenuItem::checkbox(
        id="allow_lan",
        label="放行局域网请求",
        checked=lan_on,
      ),
      @systray.TrayMenuItem::checkbox(
        id="allow_public",
        label="[危险] 放行非局域网请求",
        checked=public_on,
      ),
      @systray.TrayMenuItem::checkbox(
        id="allow_cgnat",
        label="额外豁免 100.64/10（内网穿透）",
        checked=cgnat_on,
      ),
      @systray.TrayMenuItem::checkbox(
        id="boot",
        label=if @util.is_linux() {
          "开机启动（使用 systemd）"
        } else {
          "开机启动"
        },
        checked=boot_on,
      ),
    ]
    if @util.is_linux() {
      items.push(@systray.TrayMenuItem::separator())
      items.push(
        @systray.TrayMenuItem::checkbox(
          id="cursor_track",
          label="在截图里标出鼠标位置",
          checked=cursor_on,
        ),
      )
      items.push(
        @systray.TrayMenuItem::checkbox(
          id="dnd_screen_share",
          label=if has_kwrite {
            "共享屏幕时不进勿扰模式"
          } else {
            "共享屏幕时不进勿扰模式（这台机器上没有 kwriteconfig6）"
          },
          checked=dnd_off,
          enabled=has_kwrite,
        ),
      )
      items.push(@systray.TrayMenuItem::separator())
      items.push(
        @systray.TrayMenuItem::normal(
          id="reauth",
          label="重新授权屏幕共享…",
        ),
      )
    } else {
      items.push(@systray.TrayMenuItem::separator())
    }
    items.push(
      @systray.TrayMenuItem::normal(id="restart", label="重启服务"),
    )
    items.push(@systray.TrayMenuItem::separator())
    items.push(
      @systray.TrayMenuItem::normal(
        id="quit",
        label="停止服务并退出托盘",
      ),
    )
    items
  }
  let sync_menu = fn() { let _ = t.set_menu(build_menu()) }
  sync_menu()
  match t.show() {
    Ok(_) => ()
    Err(e) => {
      eprintln("托盘显示失败：\{e}")
      t.destroy()
      exit_now(1)
      return
    }
  }
  watch_stop()
  write_tray_owner()
  let mut running = true
  let mut last_poll = 0L
  let mut last_icon = init_icon
  while running {
    if should_stop() != 0 {
      if @util.is_linux() {
        cursor_tracking_off()
      } else {
        stop_child_service()
      }
      remove_tray_owner()
      t.destroy()
      exit_now(0)
    }
    match t.pump(blocking=false) {
      Ok(true) => ()
      Ok(false) => {
        running = false
        continue
      }
      Err(e) => {
        eprintln("托盘事件循环出错：\{e}")
        running = false
        continue
      }
    }
    for ev in t.drain_events() {
      match ev {
        Click => open_url("\{base}/")
        RightClick | DoubleClick => ()
        MenuItemClick("open") => open_url("\{base}/")
        MenuItemClick("allow_lan") => {
          let next = !lan_on
          let (_, cur_public, cur_cgnat) = read_access()
          if write_access(next, cur_public, cur_cgnat) {
            lan_on = next
          } else {
            alert(
              "访问控制设置失败", "写配置或重启服务失败了。可以检查配置目录是否可写。",
              "access",
            )
          }
          sync_menu()
        }
        MenuItemClick("allow_public") => {
          let next = !public_on
          let (cur_lan, _, cur_cgnat) = read_access()
          if write_access(cur_lan, next, cur_cgnat) {
            public_on = next
          } else {
            alert(
              "访问控制设置失败", "写配置或重启服务失败了。可以检查配置目录是否可写。",
              "access",
            )
          }
          sync_menu()
        }
        MenuItemClick("allow_cgnat") => {
          let next = !cgnat_on
          let (cur_lan, cur_public, _) = read_access()
          if write_access(cur_lan, cur_public, next) {
            cgnat_on = next
            if next {
              inform(
                "已放宽 100.64/10", "运营商级 NAT 段现在也算局域网，和「放行局域网请求」用同一个开关。\n\nTailscale、内网穿透这类工具常把地址落在这里。如果你的穿透地址不是这段，用不到这个选项，建议关掉。",
              )
            }
          } else {
            alert(
              "访问控制设置失败", "写配置或重启服务失败了。可以检查配置目录是否可写。",
              "access",
            )
          }
          sync_menu()
        }
        MenuItemClick("boot") =>
          if system_unit_conflict() {
            alert(
              "无法用托盘管理开机启动", "检测到系统级（非 --user）的同名 systemd unit。\n托盘只能用 systemctl --user 管理用户级 unit，对系统级无效。\n\n请自行用 sudo systemctl disable screen-kacha 处理，或先删掉系统级 unit。",
              "sysunit",
            )
          } else {
            let next = !boot_on
            if set_boot(next) {
              boot_on = next
            } else {
              let msg = if @util.is_linux() {
                "调用 systemctl 失败了。可以用 journalctl --user -xe 看看具体原因。"
              } else {
                "写入系统开机启动项失败了。请检查当前用户权限或安全软件拦截。"
              }
              alert("开机启动设置失败", msg, "boot")
            }
            sync_menu()
          }
        MenuItemClick("cursor_track") => {
          let next = !cursor_on
          if next {
            if cursor_tracking_on(helper) {
              cursor_on = true
            } else {
              alert(
                "开不了鼠标坐标跟踪", "挂载 KWin 脚本或等坐标失败。可能的原因：KWin 的 Scripting 接口没响应、脚本文件写不进去、坐标进程抢不到 D-Bus 名字。",
                "cursor",
              )
            }
          } else {
            cursor_tracking_off()
            cursor_on = false
          }
          sync_menu()
        }
        MenuItemClick("dnd_screen_share") => {
          let next = !dnd_off
          if !write_dnd_on_screen_share(!next) {
            alert(
              "改不了勿扰设置", "写 plasmanotifyrc 失败了：可能是这台机器上没有 kwriteconfig6，或者 ~/.config/plasmanotifyrc 写不进去。",
              "dnd",
            )
          } else {
            dnd_off = next
            restart_portal_session()
          }
          sync_menu()
        }
        MenuItemClick("reauth") =>
          if reauthorize_portal() {
            inform(
              "已经重新发起授权", "系统会弹出屏幕共享的授权框，选要共享的那块屏幕或虚拟屏幕就行。",
            )
          } else {
            alert(
              "重新授权失败", "清不掉旧的授权记录，或者重启服务失败。",
              "portal",
            )
          }
        MenuItemClick("restart") =>
          if !restart_service(port) {
            alert(
              "重启服务失败", "重启截图服务进程失败，请确认 screen-kacha 与托盘在同一目录。",
              "service",
            )
          }
        MenuItemClick("quit") => {
          if @util.is_linux() {
            quit_and_stop_units()
          } else {
            stop_child_service()
            remove_tray_owner()
          }
          t.destroy()
          exit_now(0)
        }
        MenuItemClick(_) => ()
      }
    }
    let now = @util.now_ms()
    if last_poll == 0L || now - last_poll >= 2000L {
      last_poll = now
      last_icon = poll_icon(t, port, last_icon, icon_map)
      write_tray_owner()
    }
    let _ = child_service_alive()
    sleep_ms(50)
  }
  remove_tray_owner()
  t.destroy()
}
