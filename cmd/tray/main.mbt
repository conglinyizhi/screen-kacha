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
///
/// 两样都更新：原来只换图标，`health_state` 算出的那句说明被 `let (_icon, _say)`
/// 直接丢掉，于是黄灯和红灯为什么亮，用户在托盘上看不出任何原因。
fn poll_icon(t : @sni.Tray, base : String) -> Unit {
  let body = capture("curl -s --max-time 2 '\{base}/health'", 2048)
  let st = judge_health(parse_health(body))
  t.set_icon_name(st.icon)
  t.set_title(st.title)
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
  let out = capture("cat '\{path}' 2>/dev/null", limit)
  // capture 填满缓冲说明可能被截断，这种内容不能信
  if out.length() >= limit {
    return None
  }
  Some(out)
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
  if run_status("systemctl --user restart screen-kacha.service") != 0 {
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
  let out = capture(
    "systemctl --user is-enabled screen-kacha.service screen-kacha-tray.service 2>/dev/null | grep -c enabled",
    64,
  )
  @util.parse_int(out.trim(), 0) >= 2
}

///|
/// 开/关两个 unit 的开机启动。失败返回 false。
fn set_boot(on : Bool) -> Bool {
  let verb = if on { "enable" } else { "disable" }
  run_status(
    "systemctl --user \{verb} screen-kacha.service screen-kacha-tray.service",
  ) ==
  0
}

///|
/// 重启服务。失败返回 false。
fn restart_service() -> Bool {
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
  restart_service()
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
  let cfg = @sni.default_tray_config(
    "screen-kacha", "screen-kacha 屏幕快照", "video-display",
  )
  let t = @sni.tray(cfg)
  t.on("open", "打开 :\{port} 页面", fn(_) { sh("xdg-open '\{base}/'") })
  |> ignore
  t.separator()
  let (lan_on, public_on, cgnat_on) = read_access()
  let cb_lan = t.checkbox("allow_lan", "放行局域网请求", lan_on, fn(
    item,
  ) {
    let (_, cur_public, cur_cgnat) = read_access()
    if !write_access(item.checked(), cur_public, cur_cgnat) {
      alert(
        "访问控制设置失败", "写配置或重启服务失败了。可以检查 ~/.config/screen-kacha/ 是否可写，或用 journalctl --user -xe 看原因。",
        "access",
      )
      item.set_checked(!item.checked())
    }
  })
  let cb_public = t.checkbox(
    "allow_public",
    "[危险] 放行非局域网请求",
    public_on,
    fn(item) {
      let (cur_lan, _, cur_cgnat) = read_access()
      if !write_access(cur_lan, item.checked(), cur_cgnat) {
        alert(
          "访问控制设置失败", "写配置或重启服务失败了。可以检查 ~/.config/screen-kacha/ 是否可写，或用 journalctl --user -xe 看原因。",
          "access",
        )
        item.set_checked(!item.checked())
      }
    },
  )
  // 额外豁免：把 100.64/10 也算局域网。
  //
  // 这一段不属于 RFC1918，公网上确实分配过，所以默认关着。
  // Tailscale、内网穿透这些工具会把流量落在 100.64.x.x，用户遇到
  // 「明明在同一张网里却 403」时才需要它。开启时给一段说明，
  // 让人知道刚才放宽了什么，而不是点完不知道发生了什么。
  let cb_cgnat = t.checkbox(
    "allow_cgnat",
    "额外豁免 100.64/10（内网穿透）",
    cgnat_on,
    fn(item) {
      let (cur_lan, cur_public, _) = read_access()
      let on = item.checked()
      if !write_access(cur_lan, cur_public, on) {
        alert(
          "访问控制设置失败", "写配置或重启服务失败了。可以检查 ~/.config/screen-kacha/ 是否可写，或用 journalctl --user -xe 看原因。",
          "access",
        )
        item.set_checked(!on)
        return
      }
      if on {
        inform(
          "已放宽 100.64/10", "运营商级 NAT 段现在也算局域网，和「放行局域网请求」用同一个开关。\n\nTailscale、内网穿透这类工具常把地址落在这里。如果你的穿透地址不是这段，用不到这个选项，建议关掉。",
        )
      }
    },
  )
  let cb_boot = t.checkbox(
    "boot",
    "开机启动（使用 systemd）",
    boot_enabled(),
    fn(item) {
      if system_unit_conflict() {
        alert(
          "无法用托盘管理开机启动", "检测到系统级（非 --user）的同名 systemd unit。\n托盘只能用 systemctl --user 管理用户级 unit，对系统级无效。\n\n请自行用 sudo systemctl disable screen-kacha 处理，或先删掉系统级 unit。",
          "sysunit",
        )
        // 勾选状态以真实状态为准，避免看起来像生效了
        item.set_checked(!item.checked())
        return
      }
      let on = item.checked()
      if !set_boot(on) {
        alert(
          "开机启动设置失败", "调用 systemctl 失败了。可以用 journalctl --user -xe 看看具体原因。",
          "boot",
        )
        item.set_checked(!on)
        return
      }
    },
  )
  let _ = (cb_lan, cb_public, cb_cgnat, cb_boot)
  t.separator()
  // 光标跟踪：临时挂一个 KWin 脚本 + 一个收坐标的小进程，勾掉就全撤
  let cb_cursor = t.checkbox(
    "cursor_track",
    "在截图里标出鼠标位置",
    cursor_pos_fresh(),
    fn(item) {
      if item.checked() {
        if !cursor_tracking_on(helper) {
          alert(
            "开不了鼠标坐标跟踪", "挂载 KWin 脚本或等坐标失败。可能的原因：KWin 的 Scripting 接口没响应、脚本文件写不进去、坐标进程抢不到 D-Bus 名字。用 journalctl --user -u screen-kacha-tray 能看到托盘这边的动作。",
            "cursor",
          )
          item.set_checked(false)
        }
      } else {
        cursor_tracking_off()
      }
    },
  )
  let _ = cb_cursor
  // 共享屏幕时 Plasma 会自动进勿扰模式。这不是本项目开的：portal 每建一个
  // ScreenCast 会话就挂一个通知抑制，Plasma 读的是 plasmanotifyrc 里
  // `[DoNotDisturb] WhenScreenSharing`，默认 true。
  //
  // 勾选 = 不要这个行为（把那一项写成 false），不勾 = 交回 Plasma 的默认值。
  // 反着表达（勾上 = 保留默认）会让「勾」同时表示两件相反的事，所以按
  // 「勾 = 阻止勿扰」组织，也就是勾 = 配置里的 false。
  let dnd_item = t.checkbox(
    "dnd_screen_share",
    "共享屏幕时不进勿扰模式",
    !dnd_on_screen_share(),
    fn(item) {
      // 勾上就是不要勿扰，所以写进去的 Plasma 值是勾选状态的反面
      if !write_dnd_on_screen_share(!item.checked()) {
        item.set_checked(!item.checked())
        alert(
          "改不了勿扰设置", "写 plasmanotifyrc 失败了：可能是这台机器上没有 kwriteconfig6（比如不是 KDE 桌面），或者 ~/.config/plasmanotifyrc 写不进去。\n\n托盘这边具体报了什么，可以用 journalctl --user -u screen-kacha-tray 看。",
          "dnd",
        )
        return
      }
      // 写成功了才重建会话：这一步会让截图断十几秒，失败时不该白断
      restart_portal_session()
    },
  )
  // 没有 kconfig 工具（非 KDE 桌面）时置灰。菜单项留在原地，用户知道有这回事；
  // 判据是 PATH 里有没有 kwriteconfig6 —— 写这一项全靠它，没有它就没什么可点的。
  // 置灰而不是点了报错：这类机器上用户本来就不该被一个对话框拦住。
  //
  // 置灰只挡住「点」这一层，菜单分发本身不看 enabled。真有事件漏进来也不怕：
  // 写会失败，上面那条回滚 + alert 兜着。
  if !has("kwriteconfig6") {
    dnd_item.set_enabled(false)
    dnd_item.set_title(
      "共享屏幕时不进勿扰模式（这台机器上没有 kwriteconfig6）",
    )
  }
  t.separator()
  // 授权框选错了屏幕的唯一出路：portal 记着上次的选择，只有清掉记录才会重新问
  t.on("reauth", "重新授权屏幕共享…", fn(_) {
    if reauthorize_portal() {
      inform(
        "已经重新发起授权", "系统会弹出屏幕共享的授权框，选要共享的那块屏幕或虚拟屏幕就行。\n\n没弹的话检查 screen-kacha-portal-loop 进程在不在（journalctl --user -b | grep portal 也能看到它报什么）。",
      )
    } else {
      alert(
        "重新授权失败", "清不掉旧的授权记录，或者重启服务失败。可以手动执行：\nrm -f ~/.local/state/screen-kacha/portal.token\nsystemctl --user restart screen-kacha",
        "portal",
      )
    }
  })
  |> ignore
  t.on("restart", "重启服务", fn(_) {
    if !restart_service() {
      alert(
        "重启服务失败", "systemctl 调用返回了非零退出码。可以用 systemctl --user status screen-kacha 看看状态。",
        "service",
      )
    }
  })
  |> ignore
  t.separator()
  // 左键点图标直接开页面
  t.on_click(fn(_x, _y) { sh("xdg-open '\{base}/'") })
  // 文案要如实：这一下不只是把图标从托盘上拿掉，服务也会一起停。
  // 旧文案「退出托盘（直到下次开机）」想说的是「systemd 会把我拉回来」，
  // 现在靠显式 stop 解决了那个问题，那句话就成了半句谎话。
  t.on("quit", "停止服务并退出托盘", fn(_) {
    quit_and_stop_units()
    exit_now(0)
  })
  |> ignore
  // systemd 重启（SIGTERM）不会走菜单的退出口，这里把收摊补上。
  // 不补的话：KWin 脚本还挂着、helper 还占着 D-Bus 名字，
  // 每重启一次托盘就多留一份，下次勾选会直接复用这个僵尸。
  //
  // 这条路只许收本地的东西，绝不许停 unit。SIGTERM 不只有「用户要停」这一种
  // 来源：systemd 重启托盘、崩溃后自动拉起、`systemctl restart`，全都落到这里。
  // 在这儿停服务的话，任何一次托盘重启都会顺手把服务带走 —— 服务本来跑得好好的，
  // 用户也没点退出，屏幕就黑了。
  watch_stop()
  // 先写一次心跳再进循环：服务那边看到 tray.owner 就知道有个托盘在跑，
  // 不用干等第一个 tick。之后每 5 秒跟 tick 一起重写。
  write_tray_owner()
  // 每 2 秒做两件事：查一次健康状态换图标，写一次心跳让服务知道我们还活着。
  //
  // 原来是 5 秒。服务自己重启只要不到一秒就能重新出帧（portal 会话靠
  // restore_token 静默恢复），可图标是轮询出来的，最坏要等满一个周期才变。
  // 用户看到的就是「已经好了，图标还黄着」——等待感全来自这一跳。
  // 一次 curl 打的是本机环回，2 秒一次的开销可以忽略。
  match
    t.run_with_tick(
      fn() {
        if should_stop() != 0 {
          cursor_tracking_off()
          remove_tray_owner()
          exit_now(0)
        }
        poll_icon(t, base)
        // 心跳跟着同一个 tick 走：托盘活着但服务死了的时候，
        // 这里写下的时间戳就是「最后一次活着」的证据
        write_tray_owner()
      },
      2000,
    ) {
    Ok(_) => eprintln("托盘事件循环已结束")
    Err(code) => eprintln("托盘启动失败，错误码 \{code}")
  }
  // 循环自己结束（信号把 poll 打断、启动就失败）时也把心跳记录带走：
  // 留着它，服务过十几秒就会对一个早就退出的托盘做一次「清理」，
  // 日志里多一条假警报。
  remove_tray_owner()
}
