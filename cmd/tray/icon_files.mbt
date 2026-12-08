///|
/// 为非 Linux 平台（Windows `.ico` / macOS `.png`）释放内嵌的 44×44 状态图标到状态目录，
/// 返回 `图标名 -> 本地绝对路径` 映射；Linux 返回空表继续走系统图标主题。
fn prepare_tray_icons() -> Map[String, String] {
  let out : Map[String, String] = Map([])
  if @util.is_linux() {
    return out
  }
  let base_dir = match @util.state_dir() {
    Some(d) => "\{d}/icons"
    None => return out
  }
  let decoded = @embed.decode_all(emb_paths, emb_data)
  let names = [
    "screen-kacha-ok", "screen-kacha-warn", "screen-kacha-down", "screen-kacha-dead",
  ]
  let is_win = @util.is_windows()
  for name in names {
    let key = "/\{name}-44.png"
    match decoded.get(key) {
      Some(png) => {
        let ext = if is_win { "ico" } else { "png" }
        let path = "\{base_dir}/\{name}.\{ext}"
        let payload = if is_win { wrap_png_as_ico(png) } else { png }
        if @util.write_atomic(path, payload) == 0 {
          out.set(name, path)
        }
      }
      None => ()
    }
  }
  out
}

///|
/// 把单张 PNG（≤ 256×256，这里固定 44×44）打包成 Vista+ 支持的 PNG-in-ICO 字节流。
fn wrap_png_as_ico(png : Bytes) -> Bytes {
  let sz = png.length()
  let buf : Array[Byte] = [
    // ICONDIR: reserved=0, type=1(ICO), count=1
    b'\x00',
    b'\x00',
    b'\x01',
    b'\x00',
    b'\x01',
    b'\x00',
    // ICONDIRENTRY: width=44, height=44, colorCount=0, reserved=0
    b'\x2c',
    b'\x2c',
    b'\x00',
    b'\x00',
    // planes=1, bpp=32 (little-endian)
    b'\x01',
    b'\x00',
    b'\x20',
    b'\x00',
    // bytesInRes (uint32 LE)
    (sz & 0xFF).to_byte(),
    ((sz >> 8) & 0xFF).to_byte(),
    ((sz >> 16) & 0xFF).to_byte(),
    ((sz >> 24) & 0xFF).to_byte(),
    // imageOffset = 6 + 16 = 22 (uint32 LE)
    b'\x16',
    b'\x00',
    b'\x00',
    b'\x00',
  ]
  for i in 0..<sz {
    buf.push(png[i])
  }
  Bytes::from_array(buf)
}

///|
/// 把状态名解析为实际传给 `justjavac/tray` 的参数：
/// 映射表命中则用本地文件绝对路径，否则退回原图标名。
fn resolve_tray_icon_arg(
  name : String,
  icon_map : Map[String, String],
) -> String {
  match icon_map.get(name) {
    Some(path) => path
    None => name
  }
}
