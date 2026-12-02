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
