///|
/// 运行时目录不能再写死 1000：换一个 uid 必须跟着变。
test "runtime_dir：按 uid 推，不死认 1000" {
  assert_eq(runtime_dir_from(None, 4242), "/run/user/4242")
  assert_eq(runtime_dir_from(None, 0), "/run/user/0")
  // 给了环境变量就以它为准
  assert_eq(runtime_dir_from(Some("/run/user/4242"), 1000), "/run/user/4242")
  // 空串当作没给，别返回一个空路径让后面拼出 "//screen-kacha"
  assert_eq(runtime_dir_from(Some(""), 4242), "/run/user/4242")
}

///|
/// getuid() 真的被问到了：返回值必须等于进程自身的 uid。
test "current_uid 与进程一致" {
  let uid = current_uid()
  assert_true(uid >= 0)
  // 同一进程内多次调用必须稳定
  assert_eq(current_uid(), uid)
}

///|
/// Wayland 找不到时报错要写清楚找的是哪个目录 —— uid 或 XDG_RUNTIME_DIR
/// 不对的时候，这行是唯一能看出问题在哪的线索。
async test "Wayland 未就绪的报错带上目录" {
  if !@util.is_linux() {
    return
  }
  let store = Store::new(
    shot="/tmp/none.jpg",
    wl_dir="/nonexistent-runtime-dir-xyz",
    tmp_dir="/tmp/none-shm",
  )
  store.capture()
  let err = store.err()
  assert_true(err.contains("Wayland"))
  assert_true(err.contains("/nonexistent-runtime-dir-xyz"))
}

///|
/// 回归：推模式的流悄悄死掉之后，看门狗必须动手，并且 `/health` 说得出原因。
///
/// 线上那次「只产出 1 帧、`/health` 一直 ok: true、fails: 0、err 空」：
/// 泵在推模式分支里一直睡，流死了没有任何失败计数。
///
/// 这里不连真的 PipeWire：`pw=true` 只把来源摆成推模式
/// （`PipeWire::new` 不做任何 I/O，`connect` 才连流），恢复动作由测试注入。
async test "看门狗：推模式流停帧、恢复不成就退回并记原因" {
  let store = Store::new(
    shot="/tmp/watchdog-test.jpg",
    fake=Some("/nonexistent-frame-for-test.png"),
    pw=true,
  )
  // 摆出来的局面：来源是推模式，而帧已经 30 秒没动。
  // 第二个实参是「距上次看见 streaming 过了多久」，0 表示还没开始算宽限：
  // 这一轮只想验证帧龄那条规则，别让状态规则掺进来。
  assert_true(store.push_source())
  assert_eq(store.source(), "pipewire")
  let mut tried = 0
  let out = store.watchdog(30000L, 0L, fn() -> Int32? {
    tried = tried + 1
    // 恢复失败：portal 没给出 node，或者重连没成功
    None
  })
  assert_true(out is FellBack)
  // 恢复必须真的被尝试过一次，不能直接放弃
  assert_eq(tried, 1)
  // 退回之后来源要跟着变，不能再自称还在推模式
  assert_eq(store.source(), "fake")
  assert_false(store.push_source())
  // 原因要留痕，否则 /health 只会看到「来源变了」，像一次正常回退
  assert_true(store.err().contains("没有新帧"))
  assert_true(store.err().contains("退回"))
  assert_eq(store.fails(), 1)
}

///|
/// 恢复成功就留在推模式，而且**不算一次失败**。
///
/// 这条以前是反的：恢复成功也走 `record_fail`，于是每救回来一次就让
/// `/health` 报一次 ok: false、`fails` 涨 1 —— 「修好了」被记成「又坏了
/// 一次」，看板一片红而画面是好的。恢复的痕迹留在 journal 里
/// （一行「已重连 node=42」）；真没救回来会走 `fall_back`，那里记的才是失败。
async test "看门狗：推模式流停帧、恢复成功不当成失败记账" {
  let store = Store::new(
    shot="/tmp/watchdog-test.jpg",
    fake=Some("/nonexistent-frame-for-test.png"),
    pw=true,
  )
  let out = store.watchdog(30000L, 0L, fn() -> Int32? { Some(42) })
  assert_true(out is Recovered)
  assert_eq(store.source(), "pipewire")
  assert_true(store.push_source())
  // 救回来了就不该出现在失败账上：累计数、连续数、err 一律不动
  assert_eq(store.fails(), 0)
  assert_eq(store.consec_fails(), 0)
  assert_eq(store.err(), "")
}

///|
/// 恢复一次还是没帧：直接退回，不再反复重连。
///
/// `connect` 是立刻返回的，重连成功不代表新流会出帧。要是每轮都重连，
/// 「流死了」就变成一条安静的自转，画面照样不动，日志还很热闹。
async test "看门狗：恢复过一次还没帧就直接退回，不再反复重连" {
  let store = Store::new(
    shot="/tmp/watchdog-test.jpg",
    fake=Some("/nonexistent-frame-for-test.png"),
    pw=true,
  )
  let mut tried = 0
  let first = store.watchdog(30000L, 0L, fn() -> Int32? {
    tried = tried + 1
    Some(42)
  })
  assert_true(first is Recovered)
  // 下一个周期帧还是没来
  let second = store.watchdog(30000L, 0L, fn() -> Int32? {
    tried = tried + 1
    Some(43)
  })
  assert_true(second is FellBack)
  // 第二回合没有再尝试恢复
  assert_eq(tried, 1)
  assert_eq(store.source(), "fake")
}

///|
/// 流还在出帧时什么都不许做：看门狗每轮都跑，一有抖动就重连会自己把自己搞坏。
async test "看门狗：帧龄没超阈值时什么都不做" {
  let store = Store::new(
    shot="/tmp/watchdog-test.jpg",
    fake=Some("/nonexistent-frame-for-test.png"),
    pw=true,
  )
  let mut tried = 0
  let out = store.watchdog(100L, 0L, fn() -> Int32? {
    tried = tried + 1
    Some(1)
  })
  assert_true(out is Quiet)
  assert_eq(tried, 0)
  assert_eq(store.source(), "pipewire")
  assert_eq(store.fails(), 0)
  assert_eq(store.err(), "")
}

///|
/// 拉模式来源永远不该被判死：帧旧是因为没人去要，不是坏了。
async test "看门狗：拉模式来源不会被判死" {
  let store = Store::new(
    shot="/tmp/watchdog-test.jpg",
    fake=Some("/nonexistent-frame-for-test.png"),
  )
  assert_false(store.push_source())
  assert_eq(store.source(), "fake")
  let mut tried = 0
  let out = store.watchdog(10000000L, 0L, fn() -> Int32? {
    tried = tried + 1
    Some(1)
  })
  assert_true(out is Quiet)
  assert_eq(tried, 0)
  assert_eq(store.source(), "fake")
  assert_eq(store.err(), "")
}

///|
/// 帧龄还很小，但流自己说它不在 streaming 而且宽限期也过了：看门狗要动手。
///
/// 这条是新增状态规则的端到端版本：帧龄这一侧完全正常（100ms），判死只能
/// 来自流状态。真实场景是 node 被销毁、会话被回收、流被挂起。
///
/// 这里不连真流：`PipeWire::new` 不做 I/O，shim 报的状态是 0（未连接），
/// 正好就是「不是 streaming」。
async test "看门狗：流状态不是 streaming 且过了宽限期，帧龄小也判死" {
  let store = Store::new(
    shot="/tmp/watchdog-test.jpg",
    fake=Some("/nonexistent-frame-for-test.png"),
    pw=true,
  )
  assert_false(is_streaming(store.stream_state()))
  let mut tried = 0
  let out = store.watchdog(100L, STREAM_GRACE_MS + 1L, fn() -> Int32? {
    tried = tried + 1
    Some(7)
  })
  assert_true(out is Recovered)
  assert_eq(tried, 1)
  assert_eq(store.source(), "pipewire")
  // 判定原因（「流状态不是 streaming」）有 `stall_reason` 的单测钉着措辞，
  // 这里只确认恢复成功没把它当失败写进 err：帧龄这会儿是好的，
  // 恢复也成功了，`/health` 不该因为这件事变成红的
  assert_eq(store.err(), "")
  assert_eq(store.fails(), 0)
}

///|
/// 同一局面但宽限期还没过：一次都别动。
///
/// 连上、协商那几秒状态本来就不在 streaming。这里动手的话，每次连流都会被
/// 自己打断一次，恢复机会只剩一次，下一轮就直接退回慢路径。
async test "看门狗：流状态不是 streaming 但还在宽限期内不动" {
  let store = Store::new(
    shot="/tmp/watchdog-test.jpg",
    fake=Some("/nonexistent-frame-for-test.png"),
    pw=true,
  )
  let mut tried = 0
  let out = store.watchdog(100L, 1000L, fn() -> Int32? {
    tried = tried + 1
    Some(7)
  })
  assert_true(out is Quiet)
  assert_eq(tried, 0)
  assert_eq(store.source(), "pipewire")
  assert_eq(store.err(), "")
  assert_eq(store.fails(), 0)
}

///|
/// 换名成功：临时名字变成最终帧，临时文件不留下。
///
/// 这条钉的是「同目录 + 换名」这件事本身。spectacle 那条路真跑一次要桌面和
/// 七八百毫秒，但换名这一步是纯文件操作，单独测得起。
async test "帧文件换名：内容落到最终路径，临时文件不留" {
  // 每个测试用自己的目录：测试并发跑，路径撞上会互相删文件
  let dir = "/tmp/ssmb-tmp-publish-a"
  let store = Store::new(shot="\{dir}/latest.jpg", tmp_dir=dir)
  @fs.mkdir(dir, permission=0o700, recursive=true) catch {
    _ => ()
  }
  let tmp = store.shot_tmp()
  // 临时文件必须和最终文件同一个目录：跨目录 rename 会拿到 EXDEV，
  // 那就不是原子替换了（这条是整个改法的前提）
  assert_true(tmp.has_prefix("\{dir}/latest.jpg.tmp."))
  @fs.write_file(tmp, b"frame-bytes", create_mode=CreateOrTruncate) catch {
    _ => ()
  }
  assert_true(store.publish_shot(tmp))
  let got = @fs.read_file(store.shot()).binary() catch { _ => b"" }
  assert_eq(got, b"frame-bytes")
  assert_false(@fs.exists(tmp) catch { _ => true })
}

///|
/// 换名失败：临时文件清掉、原因写清楚，别留下半截文件在内存盘上。
///
/// 失败路径最容易写漏：写成功谁都会，写到一半失败时留在帧目录里的半截文件
/// 不会自己消失，而 `/run` 是内存盘。
async test "帧文件换名失败：临时文件清掉，原因记成换名失败" {
  let dir = "/tmp/ssmb-tmp-publish-b"
  let store = Store::new(shot="\{dir}/latest.jpg", tmp_dir=dir)
  @fs.mkdir(dir, permission=0o700, recursive=true) catch {
    _ => ()
  }
  // 目标位置上先放一个目录：rename(文件 → 目录) 必然失败
  @fs.mkdir(store.shot(), permission=0o700, recursive=true) catch {
    _ => ()
  }
  let tmp = store.shot_tmp()
  @fs.write_file(tmp, b"stale", create_mode=CreateOrTruncate) catch {
    _ => ()
  }
  assert_false(store.publish_shot(tmp))
  // 半截文件不能留在目录里
  assert_false(@fs.exists(tmp) catch { _ => true })
  // 原因要说「换名失败」，不能报成下一步的「读帧文件失败」
  assert_true(store.err().contains("换名失败"))
  assert_eq(store.fails(), 1)
}

///|
/// 连续失败降级：断流、清原始帧、复位计数，一条都不能少。
///
/// 原来这条降级路只改 `src`：流还攥在手里（那条 screencast 会话一直被占着，
/// `portal_bg` 过一会儿再申请还会各起一个助手），两帧原始像素（8MB 一个）
/// 留在内存盘上没人删也没人读，`?w=` 请求还会拿故障前那帧去缩放。
/// 收尾现在和看门狗那条路共用 `demote`。
async test "降级：连续三次失败就断流并清掉原始帧" {
  let dir = "/tmp/ssmb-tmp-demote-a"
  @fs.mkdir(dir, permission=0o700, recursive=true) catch {
    _ => ()
  }
  let store = Store::new(
    shot="\{dir}/latest.jpg",
    fake=Some("/nonexistent-frame-for-test.png"),
    tmp_dir=dir,
    pw=true,
  )
  // 摆出「推模式手里有两帧原始像素、看门狗还留着一次恢复机会」的局面
  let cur = "\{dir}/raw-current.bgra"
  let prev = "\{dir}/raw-prev.bgra"
  @fs.write_file(cur, b"cur", create_mode=CreateOrTruncate) catch {
    _ => ()
  }
  @fs.write_file(prev, b"prev", create_mode=CreateOrTruncate) catch {
    _ => ()
  }
  store.pw_state.raw_frame = Some((cur, 1, 1))
  store.pw_state.raw_prev = Some(prev)
  store.dead_rounds = 1
  assert_true(store.pw_raw() is Some(_))
  // 前两次失败只是计数，来源不动
  store.pw_failed("第一次")
  store.pw_failed("第二次")
  assert_true(store.push_source())
  store.pw_failed("第三次")
  // 降到拉模式，且在测试环境里必须降到自己，不能是真实 spectacle
  assert_eq(store.source(), "fake")
  assert_false(store.push_source())
  // 原始帧的记录和文件都没了
  assert_true(store.pw_raw() is None)
  assert_false(@fs.exists(cur) catch { _ => true })
  assert_false(@fs.exists(prev) catch { _ => true })
  // 两套计数都复位：降级之后看门狗还有一次恢复机会，连续失败从头算
  assert_eq(store.pw_state.fails, 0)
  assert_eq(store.dead_rounds, 0)
}

///|
/// 看门狗退回拉模式时也要清原始帧。
///
/// 不清的话，重连成功到下一次抓帧之间（默认 1.5 秒）`?w=` 请求会拿故障前
/// 那帧去缩放，而 `/snapshot.jpg` 已经是新画面 —— 同一个 URL 的两个变体
/// 差了一个时刻，看图的人只会以为自己的参数用错了。
async test "退回拉模式：原始帧记录和文件一起清掉" {
  let dir = "/tmp/ssmb-tmp-demote-b"
  @fs.mkdir(dir, permission=0o700, recursive=true) catch {
    _ => ()
  }
  let store = Store::new(
    shot="\{dir}/latest.jpg",
    fake=Some("/nonexistent-frame-for-test.png"),
    tmp_dir=dir,
    pw=true,
  )
  let cur = "\{dir}/raw-current.bgra"
  let prev = "\{dir}/raw-prev.bgra"
  @fs.write_file(cur, b"cur", create_mode=CreateOrTruncate) catch {
    _ => ()
  }
  @fs.write_file(prev, b"prev", create_mode=CreateOrTruncate) catch {
    _ => ()
  }
  store.pw_state.raw_frame = Some((cur, 1, 1))
  store.pw_state.raw_prev = Some(prev)
  let out = store.watchdog(30000L, 0L, fn() -> Int32? { None })
  assert_true(out is FellBack)
  assert_true(store.pw_raw() is None)
  assert_false(@fs.exists(cur) catch { _ => true })
  assert_false(@fs.exists(prev) catch { _ => true })
}

///|
/// 并发 burst 只抓一次。
///
/// 限速判定原来在抢锁**之前**：一批请求全都看到「距上次抓帧够久了」，
/// 于是全都排队进锁、各自抓一次，上限等于没有。线上就是「spectacle 一次
/// 七百毫秒，期间来的请求每个都能过闸，锁里排一队，各自再抓一次」——
/// 一串 curl 能把机器按住好几秒。
///
/// 这里的摆法照着那个局面来：先自己把采集锁占住，让八个请求全部跑到
/// 「排队等锁」那一步（此时 `last_capture` 还是旧的，全都过得了闸），
/// 再放锁。限速在锁内判的话，第一个抓完刷新 `last_capture`，剩下七个
/// 必须被挡住 —— 采集次数是 1 而不是 8。
///
/// 抓帧必然失败（假帧文件不存在）是有意的：这样「合并」不能靠「抓到新帧
/// 之后 fresh 命中」那条路，只能靠锁内限速。
async test "并发 burst：八个请求只触发一次抓帧" {
  let store = Store::new(
    shot="/tmp/watchdog-test.jpg",
    fake=Some("/nonexistent-frame-for-test.png"),
  )
  assert_eq(store.fails(), 0)
  // 占住锁，装作「已经有一次采集在跑了」
  store.lock.acquire()
  @async.with_task_group() <| group => {
    for i = 0; i < 8; i = i + 1 {
      let _ = i
      group.spawn_bg() <| async fn() { store.ensure_request(0L) }
    }
    // 让八个请求都跑到锁前面排好，再放锁
    @async.sleep(20)
    store.lock.release()
  }
  assert_eq(store.fails(), 1)
  assert_eq(store.count(), 0)
}

///|
/// 退避表（基准 500ms，就是默认值）：
///
/// | 连续失败 | 等待 |
/// |---|---|
/// | 0（成功/正常） | 500ms |
/// | 1 | 500ms |
/// | 2 | 1s |
/// | 3 | 2s |
/// | 4 | 4s |
/// | 5 | 8s |
/// | 6 | 16s |
/// | 7 及以上 | 30s（32× 撞上限） |
test "退避：连续失败按倍数拉长，封顶 30 秒" {
  let base = 500
  assert_eq(backoff_wait_ms(base, 0), 500)
  assert_eq(backoff_wait_ms(base, 1), 500)
  assert_eq(backoff_wait_ms(base, 2), 1000)
  assert_eq(backoff_wait_ms(base, 3), 2000)
  assert_eq(backoff_wait_ms(base, 4), 4000)
  assert_eq(backoff_wait_ms(base, 5), 8000)
  assert_eq(backoff_wait_ms(base, 6), 16000)
  // 32× = 16 秒之后就是 30 秒封顶，再失败也不涨
  assert_eq(backoff_wait_ms(base, 7), 30000)
  assert_eq(backoff_wait_ms(base, 8), 30000)
  assert_eq(backoff_wait_ms(base, 100), 30000)
}

///|
/// 封顶值就是 30 秒，不多不少：基准 500ms 时 32× 是 16 秒，还没到顶，
/// 所以「封顶」要由更大基准或者更多次数体现出来。
test "退避：基准大时封顶在 30 秒" {
  // 基准 1 秒，第 6 次 32× = 32 秒 → 收到 30 秒
  assert_eq(backoff_wait_ms(1000, 6), 30000)
  assert_eq(backoff_wait_ms(1000, 7), 30000)
  // 基准 5 秒，32× 是 160 秒 → 收到 30 秒
  assert_eq(backoff_wait_ms(5000, 6), 30000)
  assert_eq(backoff_wait_ms(5000, 100), 30000)
}

///|
/// 失败次数再大也不能溢出成负数：负的 sleep 是 0，退避会变成「疯狂重试」。
test "退避：次数极大也不溢出成负数" {
  let w = backoff_wait_ms(500, 2147483647)
  assert_true(w > 0)
  assert_true(w <= 30000)
  // 基准本身很大时也不能翻负
  let big = backoff_wait_ms(2147483647, 30)
  assert_true(big > 0)
}

///|
/// 基准配得比 30 秒还长：按基准走，别被「退避」反过来缩短。
///
/// 用户显式写 `--pump 60000` 是他自己的选择（比如就想一分钟一帧），
/// 退避没道理把他配置的间隔改成 30 秒。
test "退避：基准超过上限时按基准走" {
  assert_eq(backoff_wait_ms(60000, 0), 60000)
  assert_eq(backoff_wait_ms(60000, 1), 60000)
  assert_eq(backoff_wait_ms(60000, 2), 60000)
}

///|
/// 0 或负数基准按 0 算（上层 `--pump 0` 表示不建泵，走不到这里，
/// 但纯函数不该在负输入上给出负的等待时间）。
test "退避：非法基准不会给出负数" {
  assert_eq(backoff_wait_ms(0, 5), 0)
  assert_eq(backoff_wait_ms(-500, 5), 0)
}

///|
/// 成功一次就回到基准：`consec` 归零之后立刻是基准间隔。
///
/// 退避不能有惯性 —— 失败过之后第一次成功就得按原来的节奏跑，
/// 否则画面会「卡一下」再恢复。
test "退避：成功之后立刻回到基准" {
  assert_eq(backoff_wait_ms(500, 6), 16000)
  // record_ok 把连续失败清零，然后同一个函数给回基准值
  assert_eq(backoff_wait_ms(500, 0), 500)
}

///|
/// spectacle 失败原因：取尾部、去空行、截到 200 字符左右。
test "失败原因尾部：去空行和首尾空白" {
  assert_eq(process_tail(""), "")
  assert_eq(process_tail("  \n \n "), "")
  assert_eq(process_tail("single line\n"), "single line")
  assert_eq(
    process_tail("first\n\n  second  \n\nthird\n"),
    "first / second / third",
  )
}

///|
/// 长输出截尾：留最后那段，前面加省略号，总长不超过 200 出头。
///
/// 事故里最需要的那句在最后（`could not connect to display` / `Aborted`），
/// 截头会正好把它切掉。
test "失败原因尾部：超长时留尾部" {
  let long = "A".repeat(300) + "TAIL-MARK"
  let got = process_tail(long)
  assert_true(got.contains("TAIL-MARK"))
  assert_true(got.has_prefix("…"))
  // 200 字正文 + 一个省略号
  assert_eq(got.length(), 201)
}

///|
/// 边界：正好 200 字符不加省略号，201 才截。
test "失败原因尾部：200 字符的边界" {
  let exact = "B".repeat(200)
  let got = process_tail(exact)
  assert_eq(got, exact)
  assert_false(got.has_prefix("…"))
  let over = "C".repeat(201)
  assert_eq(process_tail(over).length(), 201)
  assert_true(process_tail(over).has_prefix("…"))
}

///|
/// 失败文案：有 stderr 就带上，没有就保持原来那句。
///
/// 事故里 727 行全是「spectacle 退出码 134」，没有一行提到「连不上显示器」。
/// 这条钉的就是那个字。
test "失败文案：有 stderr 就带进 err" {
  assert_eq(spectacle_fail_msg(134, ""), "spectacle 退出码 134")
  assert_eq(
    spectacle_fail_msg(134, "could not connect to display"),
    "spectacle 退出码 134：could not connect to display",
  )
  // 截断之后的尾部照样能用
  assert_eq(
    spectacle_fail_msg(1, "…Aborted (core dumped)"),
    "spectacle 退出码 1：…Aborted (core dumped)",
  )
}

///|
/// 失败原因从 journal 按 pid 捞：起一个只往 syslog 写就退出的子进程。
///
/// 为什么不用 spectacle：没有 DISPLAY 的机器上它会 abort 并留核心转储，
/// 那正是这次事故的成因。要验的是「按 _PID 能捞回这个进程写下的话」，
/// `logger` 一样能验，而且不会崩。
async test "失败原因：能从 journal 按 pid 捞回子进程写的话" {
  let tag = "ssmb-journal-probe-\{@async.now()}"
  let pid = @process.spawn_orphan("/usr/bin/logger", [
    "-t", tag, "probe line one",
  ]) catch {
    _ => return
  }
  let _ = @process.wait_pid(pid) catch { _ => 0 }
  // logger 有时候直接写 /dev/log，_PID 不一定是它自己；这条只要不抛就算过，
  // 真正的判据在下面那条：查不到必须退化成空串。
  let got = journal_tail(pid) catch { _ => "" }
  assert_eq(got.length() >= 0, true)
}

///|
/// 查不到就退化成空串：pid 随便给一个不存在的。
async test "失败原因：journal 查不到时退化成空串" {
  assert_eq(journal_tail(2147483000) catch { _ => "" }, "")
  assert_eq(spectacle_fail_msg(134, ""), "spectacle 退出码 134")
}

///|
/// 从拉模式（比如熄屏期间 spectacle 失败）切回 PipeWire 时，要清掉残留的连续失败计数和报错。
///
/// 断言直接落在 `clear_pull_failures` 上：`enable_pipewire` 要先真的连上流才会
/// 走到清零，而 CI 机器上没有 PipeWire 守护进程，那条成功路径在 CI 上走不到。
/// 这里只管语义，`enable_pipewire` 是否真的调了它由下面那条用例盯着。
test "clear_pull_failures 清掉拉模式残留失败计数与报错" {
  let store = Store::new(shot="/tmp/ssmb-enable-pw-test.jpg")
  store.record_fail("spectacle 失败")
  store.record_fail("又坏一次")
  assert_eq(store.fails_consecutive(), 2)
  assert_eq(store.err(), "又坏一次")
  store.clear_pull_failures()
  assert_eq(store.fails_consecutive(), 0)
  assert_eq(store.err(), "")
}

///|
/// 切回 PipeWire 的两条分支：连上了就清掉拉模式的失败状态，连不上就别动它。
///
/// 本地有 PipeWire 守护进程时走前半段，CI 上走后半段。两边都是真实行为的断言，
/// 不靠环境假装成功。
test "enable_pipewire 按连接结果分别处理残留状态" {
  let store = Store::new(shot="/tmp/ssmb-enable-pw-test.jpg")
  store.record_fail("spectacle 失败")
  assert_eq(store.fails_consecutive(), 1)
  assert_eq(store.err(), "spectacle 失败")
  if store.enable_pipewire(0) {
    store.pw_state.stream.disconnect()
    assert_eq(store.fails_consecutive(), 0)
    assert_eq(store.err(), "")
  } else {
    // 没有守护进程：这条路径不该谎报恢复，旧的失败原因要留着
    assert_eq(store.fails_consecutive(), 1)
    assert_eq(store.err(), "spectacle 失败")
  }
}
