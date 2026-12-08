///|
/// 托盘改配置只动完整 key 的那几行。
///
/// 原来是 `has_prefix("allow_lan")`：`allow_lan_next = false` 这种未知键会被
/// 改写成 `allow_lan = <值>`，而服务端只认 key 完全相等的行，两边就对不上。
test "rewrite_flags 只改完整 key" {
  let old = "# 注释\nallow_lan = true\nallow_lan_next = false\nallow = 10.0.0.1\n"
  let out = rewrite_flags(Some(old), false, false, true)
  // 该改的改了
  assert_true(out.contains("allow_lan = false"))
  assert_true(out.contains("allow_cgnat = true"))
  // 未知键原样保留，没有被吃成 allow_lan
  assert_true(out.contains("allow_lan_next = false"))
  // 注释和名单也保留
  assert_true(out.contains("# 注释"))
  assert_true(out.contains("allow = 10.0.0.1"))
}

///|
/// 缺的键要补在末尾，不能一个都不写。
test "rewrite_flags 补齐缺的键" {
  let out = rewrite_flags(None, true, false, false)
  assert_true(out.contains("allow_lan = true"))
  assert_true(out.contains("allow_public = false"))
  assert_true(out.contains("allow_cgnat = false"))
}

///|
/// 托盘那份 key 提取要和服务端同一套规则。
test "config_key 与服务端规则一致" {
  assert_eq(config_key("allow_lan = true"), Some("allow_lan"))
  assert_eq(config_key("  allow_public=false  "), Some("allow_public"))
  assert_true(config_key("# 注释") is None)
  assert_true(config_key("") is None)
}

///|
/// 写配置文件走的是「先写 .tmp 再 rename」，写完不能留下半截文件或临时文件。
///
/// 原来是 fopen(path,"w") 直接截断：写完之前主服务读到半截会让
/// parse_access 退回默认值（默认 allow_lan = true），安全开关翻到放开那一侧。
test "写配置不留临时文件，内容完整" {
  let path = "/tmp/tray-cfg-test/access.conf"
  assert_true(write_file(path, "allow_lan = false\nallow_public = false\n"))
  // 临时文件必须已经 rename 掉
  assert_eq(capture_whole("\{path}.tmp"), None)
  // 内容要完整
  assert_eq(
    capture_whole(path),
    Some("allow_lan = false\nallow_public = false\n"),
  )
}

///|
/// 托盘读布尔值也要大小写不敏感，跟服务端同一套规则。
test "托盘读布尔值大小写不敏感" {
  assert_true(flag_value("true"))
  assert_true(flag_value("True"))
  assert_true(flag_value("TRUE"))
  assert_true(flag_value(" yes "))
  assert_false(flag_value("false"))
  assert_false(flag_value("乱写"))
}

///|
/// read_flag 按完整 key 取，取不到用默认值。
test "read_flag 精确取键并支持大小写" {
  let text = "allow_lan = True\nallow_lan_next = false\n"
  assert_true(read_flag(text, "allow_lan", false))
  // 前缀相同的键不能被误取：取不到就返回默认值（这里给 false）。
  // 要是按前缀匹配，就会拿到 allow_lan 的 true。
  assert_false(read_flag(text, "allow_lan_nex", false))
  assert_true(read_flag(text, "不存在的键", true))
}

///|
/// 托盘读取的端口文件必须和服务端使用同一个 XDG 状态目录。
test "port_file_path follows XDG_STATE_HOME" {
  assert_eq(
    port_file_path_with(Some("/tmp/xdg-state"), Some("/home/user")),
    Some("/tmp/xdg-state/screen-kacha/port"),
  )
  assert_eq(
    port_file_path_with(None, Some("/home/user")),
    Some("/home/user/.local/state/screen-kacha/port"),
  )
  assert_eq(port_file_path_with(None, None), None)
}

///|
/// kreadconfig6 只输出 true / false。首尾空白（包括那个换行）要吃掉，
/// 大小写不计较 —— 手改过 plasmanotifyrc 的人写成 `True` 也能认。
test "勿扰开关解析：true 和 false 都认" {
  assert_eq(parse_plasma_flag("true"), Some(true))
  assert_eq(parse_plasma_flag("false"), Some(false))
  assert_eq(parse_plasma_flag("true\n"), Some(true))
  assert_eq(parse_plasma_flag("  false  \n"), Some(false))
  assert_eq(parse_plasma_flag("True\n"), Some(true))
  assert_eq(parse_plasma_flag("FALSE"), Some(false))
}

///|
/// 空输出有两种来源：kreadconfig6 没装（非 KDE 机器），或者 key 不存在。
/// 两种都返回 None，由调用方按 Plasma 默认值处理，不在这里替它决定。
test "勿扰开关解析：空输出返回 None" {
  assert_true(parse_plasma_flag("") is None)
  assert_true(parse_plasma_flag("\n") is None)
  assert_true(parse_plasma_flag("   \n\t") is None)
}

///|
/// 垃圾输出不能被当成 true 或 false 的一种。判错方向都比判错值严重：
/// 把「读不懂」当成 true，菜单就会显示成「没动过设置」，实际状态没人知道。
test "勿扰开关解析：垃圾输出返回 None" {
  assert_true(parse_plasma_flag("yes") is None)
  assert_true(parse_plasma_flag("1") is None)
  assert_true(parse_plasma_flag("tru") is None)
  assert_true(parse_plasma_flag("false\nbanner") is None)
  assert_true(parse_plasma_flag("kreadconfig6: command not found") is None)
}

///|
/// 读不到时的策略是「按 Plasma 默认值 true」：菜单不勾，表示没动过设置。
/// 反过来说，读得到就老实照抄，别拿默认值盖掉用户的选择。
test "勿扰开关：读不到时按 Plasma 默认值，读得到时照抄" {
  assert_true(dnd_value_or_default(""))
  assert_true(dnd_value_or_default("垃圾"))
  assert_true(dnd_value_or_default("true\n"))
  assert_false(dnd_value_or_default("false\n"))
}

///|
/// PNG-in-ICO 封装：前 6 字节 ICONDIR、第 6..22 字节 ICONDIRENTRY（44x44, 32bpp, size LE, offset=22），后面紧跟原 PNG。
test "wrap_png_as_ico 头部格式与长度正确" {
  let fake_png = b"\x89PNG\r\n\x1a\n"
  let ico = wrap_png_as_ico(fake_png)
  assert_eq(ico.length(), 22 + fake_png.length())
  assert_eq(ico[0], b'\x00')
  assert_eq(ico[2], b'\x01')
  assert_eq(ico[4], b'\x01')
  assert_eq(ico[6], b'\x2c')
  assert_eq(ico[7], b'\x2c')
  assert_eq(ico[12], b'\x20')
  assert_eq(ico[14], b'\x08')
  assert_eq(ico[18], b'\x16')
  assert_eq(ico[22], b'\x89')
  assert_eq(ico[23], b'\x50')
}

///|
/// 内嵌图标路径映射：命中用映射路径，未命中（如 Linux 空表）保留原图标名。
test "resolve_tray_icon_arg 映射命中与退回原名" {
  let m : Map[String, String] = { "screen-kacha-ok": "/tmp/ok.ico" }
  assert_eq(resolve_tray_icon_arg("screen-kacha-ok", m), "/tmp/ok.ico")
  assert_eq(resolve_tray_icon_arg("screen-kacha-warn", m), "screen-kacha-warn")
  assert_eq(
    resolve_tray_icon_arg("screen-kacha-ok", Map([])),
    "screen-kacha-ok",
  )
}
