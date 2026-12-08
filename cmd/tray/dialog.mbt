///|
/// 同步跑一条命令，返回退出码；-1 表示连 shell 都没起来。
#borrow(cmd)
extern "c" fn run_status_raw(cmd : Bytes) -> Int32 = "moonbit_screen_kacha_run_status"

///|
fn run_status(cmd : String) -> Int32 {
  run_status_raw(@util.cstr(cmd))
}

///|
/// 出错时怎么让人知道。
///
/// 顺序：KDE 的原生对话框 → 通知 → 兜底网页。
///
/// 网页只做最后一道，因为「服务起不来」本身就是常见错误，那时候
/// :8930 也打不开，只能靠前两种。
///
/// 网页不接收任意文本：只带一个错误**代号**，正文由服务端内置。
/// 早先想传 body + hash 校验，但裸 hash 谁都能算，拦不住注入；
/// 而正文如果只从固定表里查，注入面直接消失。

///|
/// 这条命令能不能用。
fn has(cmd : String) -> Bool {
  run_status("command -v \{cmd} >/dev/null 2>&1") == 0
}

///|
/// 把一次失败写进记录文件（最新的在最上面，只留最近 40 行）。
///
/// 路径只有一份，来自 `@util.state_dir()`。以前 HOME 缺失时会退回
/// `/tmp/screen-kacha-last-error.txt`，于是同一份日志可能有两个位置 ——
/// 排查的人翻错文件就会得出「没报错」的结论。现在拿不到状态目录就不写，
/// 界面上照常显示这次的错误。
///
/// 为什么不靠 journal：用户不一定会翻 `journalctl --user`，但
/// `cat` 一个固定路径谁都会。`/error.md` 里也是让人先看这个文件。
fn record_error(action : String, detail : String) -> Unit {
  let path = match @util.error_log_path() {
    Some(p) => p
    None => return
  }
  let head = "[\{@util.now_ms()}] \{action}\n  \{detail}\n"
  let old = match capture_whole(path) {
    Some(t) => t
    None => ""
  }
  let _ = write_file(path, head + old)
}

///|
#borrow(title, body)
extern "c" fn async_dialog_raw(
  title : Bytes,
  body : Bytes,
  is_error : Int32,
) -> Unit = "moonbit_screen_kacha_async_dialog"

///|
/// 弹一个错误框，并先把这次失败记下来。
pub fn alert(title : String, body : String, code : String) -> Unit {
  record_error(title, body)
  if !@util.is_linux() {
    let _ = code
    async_dialog_raw(@util.cstr(title), @util.cstr(body), 1)
    return
  }
  if has("kdialog") {
    sh("kdialog --title '\{title}' --error '\{body}'")
    return
  }
  if has("zenity") {
    sh("zenity --error --title='\{title}' --text='\{body}'")
    return
  }
  if has("notify-send") {
    sh("notify-send -u critical -a screen-kacha '\{title}' '\{body}'")
    return
  }
  // 最后兜底：让本机服务渲染一个固定文案的错误页
  open_url("http://127.0.0.1:\{resolve_port(8930)}/ui/err?code=\{code}")
}

///|
/// 普通提示框：告诉用户一件事，不写错误记录。
pub fn inform(title : String, body : String) -> Unit {
  if !@util.is_linux() {
    async_dialog_raw(@util.cstr(title), @util.cstr(body), 0)
    return
  }
  if has("kdialog") {
    sh("kdialog --title '\{title}' --msgbox '\{body}'")
    return
  }
  if has("zenity") {
    sh("zenity --info --title='\{title}' --text='\{body}'")
    return
  }
  if has("notify-send") {
    sh("notify-send -a screen-kacha '\{title}' '\{body}'")
  }
}

///|
/// 系统级（非 --user）有没有同名的 unit。
pub fn system_unit_conflict() -> Bool {
  if !@util.is_linux() {
    return false
  }
  let out = capture(
    "systemctl list-unit-files 'screen-kacha*' --no-pager 2>/dev/null | grep -c screen-kacha",
    256,
  )
  @util.parse_int(out.trim(), 0) > 0
}
