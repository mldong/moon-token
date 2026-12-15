///|
/// A31–A39、A44、A59–A60：授权快照（`P:`）与供数端口的三场景（含并发取数合并）。
///
/// 为什么必须带计数探针：**只测"权限判得对"是测不出缓存的**——缓存彻底坏了判定照样对，
/// 只是每请求多问业务一次。所以这组用例的承重断言是"问了几次"，判定结果只是配角。
/// 探针放模块级 `let`（不是结构体字段）：MoonBit 里方法对 `self` 字段的改动是否回写调用方
/// 取决于传值语义，而共享可变单元不需要赌这一点——`auth_test.mbt` 的假时钟就是这么摆的。
struct GrantProbe {
  mut calls : Int
  mut perms : Array[String]
  mut roles : Array[String]
  mut super_admin : Bool
  mut extras : Array[Map[String, String]]
}

///|
let probe : GrantProbe = {
  calls: 0,
  perms: [],
  roles: [],
  super_admin: false,
  extras: [],
}

///|
struct CountingPerms {}

///|
pub impl @port.PermissionProvider for CountingPerms with fn get_permissions(
  _self,
  _login_id,
  _device,
  extra,
) {
  probe.calls += 1
  probe.extras.push(extra)
  probe.perms
}

///|
pub impl @port.PermissionProvider for CountingPerms with fn get_roles(
  _self,
  _login_id,
  _device,
  extra,
) {
  probe.calls += 1
  probe.extras.push(extra)
  probe.roles
}

///|
pub impl @port.PermissionProvider for CountingPerms with fn is_super_admin(
  _self,
  _login_id,
  _device,
  extra,
) {
  probe.calls += 1
  probe.extras.push(extra)
  probe.super_admin
}

///|
pub extend CountingPerms with @port.PermissionProvider::{
  get_permissions,
  get_roles,
  is_super_admin,
}

///|
fn reset_probe(
  perms : Array[String],
  roles : Array[String],
  super_admin : Bool,
) -> Unit {
  probe.calls = 0
  probe.extras = []
  probe.perms = perms
  probe.roles = roles
  probe.super_admin = super_admin
}

///|
fn grant_auth_with(
  config : @app.TokenConfig,
) -> @app.TokenAuth[@mem.MemoryStore, CountingPerms] {
  let p = CountingPerms::{}
  @app.TokenAuth::new(
    "grant",
    config,
    @mem.MemoryStore::new("grant"),
    p,
    @style.opaque_style(),
  )
}

///|
fn grant_auth() -> @app.TokenAuth[@mem.MemoryStore, CountingPerms] {
  grant_auth_with(@app.TokenConfig::default())
}

///|
async test "A31 串行三次判定共用会话快照：三个供数方法各调用一次" {
  @port.set_clock(Some(fn() { 9_000_000L }))
  reset_probe(["user:info"], ["user"], false)
  let auth = grant_auth()
  let t = auth.login("u1", device="pc").token
  assert_true(auth.has_permission(t, ["user:info"]))
  assert_true(auth.has_role(t, ["user"]))
  assert_false(auth.has_permission(t, ["user:delete"]))
  // 三个供数方法各一次；再多判十次也不会涨
  assert_eq(probe.calls, 3)
  @port.set_clock(None)
}

///|
async test "A32 业务改数不会自己生效，invalidate_grants 才换快照" {
  @port.set_clock(Some(fn() { 9_100_000L }))
  reset_probe(["user:info"], [], false)
  let auth = grant_auth()
  let t = auth.login("u1", device="pc").token
  assert_true(auth.has_permission(t, ["user:info"]))
  // 模拟业务改了权限：老会话必须还看见旧数，这正是缓存的语义
  probe.perms = ["user:delete"]
  assert_true(auth.has_permission(t, ["user:info"]))
  assert_eq(probe.calls, 3)
  assert_eq(auth.invalidate_grants("u1"), 1)
  assert_false(auth.has_permission(t, ["user:info"]))
  assert_true(auth.has_permission(t, ["user:delete"]))
  assert_eq(probe.calls, 6)
  @port.set_clock(None)
}

///|
async test "A33 注销即作废快照：重新登录一定重新问业务" {
  @port.set_clock(Some(fn() { 9_200_000L }))
  reset_probe(["user:info"], [], false)
  let auth = grant_auth()
  let t = auth.login("u1", device="pc").token
  assert_true(auth.has_permission(t, ["user:info"]))
  assert_eq(probe.calls, 3)
  auth.logout(t)
  probe.perms = ["user:delete"]
  let t2 = auth.login("u1", device="pc").token
  assert_false(auth.has_permission(t2, ["user:info"]))
  assert_eq(probe.calls, 6)
  @port.set_clock(None)
}

///|
async test "A34 超管位由业务给并进快照；关掉 super_bypass 后一视同仁" {
  @port.set_clock(Some(fn() { 9_300_000L }))
  reset_probe([], [], true)
  let auth = grant_auth()
  let t = auth.login("boss", device="pc").token
  assert_true(auth.has_permission(t, ["sys:manage"]))
  assert_true(auth.has_role(t, ["any-role"]))
  let off = @app.TokenConfig::default()
  off.super_bypass = false
  let strict = grant_auth_with(off)
  let t2 = strict.login("boss", device="pc").token
  assert_false(strict.has_permission(t2, ["sys:manage"]))
  let loud = try {
    strict.check_permission(t2, ["sys:manage"])
    "没抛"
  } catch {
    err => err.message()
  }
  assert_eq(loud, "no permission: sys:manage")
  // 两个 auth 实例各自回填一次：探针是共享的，所以总数是 3+3
  assert_eq(probe.calls, 6)
  @port.set_clock(None)
}

///|
async test "A35 身份不成立就一次业务都不问：认证挡在取数前面" {
  reset_probe(["user:info"], [], false)
  let auth = grant_auth()
  let quiet = try {
    auth.authenticate("not-a-token") |> ignore
    "没抛"
  } catch {
    err => err.message()
  }
  assert_eq(quiet, "not login: UnknownToken")
  assert_eq(probe.calls, 0)
}

///|
test "A36 快照线格式原样往返，坏串读成 miss 而不是崩" {
  let record = @port.PermissionRecord::make(
    "u|1",
    ["a=b", "c;d", "e\\f", "中文权限", "g\nh"],
    ["r;1"],
    true,
    1_234L,
  )
  match @port.PermissionRecord::decode(record.encode()) {
    None => fail("往返不该丢数据")
    Some(g) => {
      assert_eq(g.login_id, "u|1")
      assert_eq(g.perms.length(), 5)
      assert_eq(g.perms[0], "a=b")
      assert_eq(g.perms[1], "c;d")
      assert_eq(g.perms[2], "e\\f")
      assert_eq(g.perms[3], "中文权限")
      assert_eq(g.perms[4], "g\nh")
      assert_eq(g.roles[0], "r;1")
      assert_true(g.super_admin)
      assert_eq(g.built_at, 1_234L)
    }
  }
  // 空集是常态（新用户没有任何权限码），必须原样回来
  let empty = @port.PermissionRecord::make("u2", [], [], false, 0L)
  match @port.PermissionRecord::decode(empty.encode()) {
    None => fail("空快照也该能往返")
    Some(g) => {
      assert_eq(g.perms.length(), 0)
      assert_eq(g.roles.length(), 0)
      assert_false(g.super_admin)
    }
  }
  // 认不出的形状 ⇒ None（调用方按 miss 处理，回头问业务）
  assert_true(@port.PermissionRecord::decode("login=x|perms=") is None)
  assert_true(@port.PermissionRecord::decode("v=1|login=") is None)
  assert_true(@port.PermissionRecord::decode("不是记录") is None)
}

///|
async test "A37 登录属性原样到供数方：三个方法都收到同一份，不传则是空表" {
  @port.set_clock(Some(fn() { 9_400_000L }))
  reset_probe(["user:info"], [], false)
  let auth = grant_auth()
  let t = auth.login(
    "u1",
    device="pc",
    extra=Some(Map([("appCode", "shop"), ("terminal", "android")])),
  ).token
  // 登录本身一次业务都不问（A35 同义），属性只是躺在会话里等认证时被还原
  assert_eq(probe.calls, 0)
  auth.authenticate(t) |> ignore
  assert_eq(probe.extras.length(), 3)
  for m in probe.extras {
    assert_eq(m.get("appCode"), Some("shop"))
    assert_eq(m.get("terminal"), Some("android"))
  }
  // 不传 extra 才是常态：收到空表，而不是一个可选值让业务每个方法都判一遍
  reset_probe([], [], false)
  let plain = auth.login("u2", device="pc").token
  auth.authenticate(plain) |> ignore
  assert_eq(probe.extras.length(), 3)
  for m in probe.extras {
    assert_eq(m.length(), 0)
  }
  @port.set_clock(None)
}

///|
async test "A38 Shared 复用会话：属性以最近一次登录为准，但旧快照不自动作废" {
  @port.set_clock(Some(fn() { 9_500_000L }))
  let cfg = @app.TokenConfig::default()
  cfg.concurrent = @port.Shared
  reset_probe(["user:info"], [], false)
  let auth = grant_auth_with(cfg)
  let first = auth.login("u1", device="pc", extra=Some(Map([("appCode", "shop")])))
  auth.authenticate(first.token) |> ignore
  assert_eq(probe.calls, 3)
  // 同设备复登：token 不变，会话上的属性换成新的一份
  let again = auth.login("u1", device="pc", extra=Some(Map([("appCode", "b2b")])))
  assert_eq(again.token, first.token)
  assert_true(again.reused)
  // 快照按 token 键、不键入 extra：这是既有语义（A32 同款），换属性要显式作废
  auth.authenticate(again.token) |> ignore
  assert_eq(probe.calls, 3)
  assert_eq(auth.invalidate_grants("u1"), 1)
  probe.extras = []
  auth.authenticate(again.token) |> ignore
  assert_eq(probe.calls, 6)
  assert_eq(probe.extras[0].get("appCode"), Some("b2b"))
  // 复登时不带属性 ⇒ 会话上原来那份不动（不是"清空"）
  probe.extras = []
  assert_eq(auth.invalidate_grants("u1"), 1)
  auth.login("u1", device="pc") |> ignore
  auth.authenticate(again.token) |> ignore
  assert_eq(probe.extras[0].get("appCode"), Some("b2b"))
  @port.set_clock(None)
}

///|
async test "A39 轮转把登录属性搬到新会话：换 token 不该换掉业务线" {
  @port.set_clock(Some(fn() { 9_600_000L }))
  reset_probe(["user:info"], [], false)
  let auth = grant_auth()
  let r = auth.login(
    "u1",
    device="pc",
    extra=Some(Map([("appCode", "shop"), ("ip", "10.0.0.1")])),
  )
  probe.extras = []
  let rotated = auth.rotate(r.refresh_token)
  // 轮转本身不问业务，它只该把旧会话的属性搬到新会话上
  assert_eq(probe.calls, 0)
  auth.authenticate(rotated.token) |> ignore
  assert_eq(probe.extras.length(), 3)
  assert_eq(probe.extras[0].get("appCode"), Some("shop"))
  assert_eq(probe.extras[0].get("ip"), Some("10.0.0.1"))
  @port.set_clock(None)
}

///|
async test "A44 按枚踢只作废那一枚的快照：同账号另一枚仍吃缓存，不多问业务" {
  @port.set_clock(Some(fn() { 9_700_000L }))
  reset_probe(["user:info"], [], false)
  let auth = grant_auth()
  let keep = auth.login("u1", device="pc").token
  let drop = auth.login("u1", device="pc").token
  assert_true(auth.has_permission(keep, ["user:info"]))
  assert_true(auth.has_permission(drop, ["user:info"]))
  // 两枚会话各问满三个供数方法
  assert_eq(probe.calls, 6)
  assert_eq(auth.kickout_token(drop), 1)
  let code = try {
    auth.check_login(drop) |> ignore
    -1
  } catch {
    err => code_of(err)
  }
  assert_eq(code, @port.KickedOut.code())
  // 留下的那枚必须还吃自己的快照：判定照旧、提问数不涨
  assert_true(auth.has_permission(keep, ["user:info"]))
  assert_eq(probe.calls, 6)
  @port.set_clock(None)
}

///|
/// A59 的慢供数探针：每个方法先真挂起一下，把并发请求压进同一个在途窗口。
/// 探针单独放 `slow_probe`，不碰其它用例共用的 `probe`——测试驱动会并跑 10 个用例，
/// 本用例一旦挂起，共享探针与全局假时钟都可能被同批其它用例改掉。
struct SlowPerms {}

///|
let slow_probe : GrantProbe = {
  calls: 0,
  perms: [],
  roles: [],
  super_admin: false,
  extras: [],
}

///|
fn reset_slow_probe(
  perms : Array[String],
  roles : Array[String],
  super_admin : Bool,
) -> Unit {
  slow_probe.calls = 0
  slow_probe.extras = []
  slow_probe.perms = perms
  slow_probe.roles = roles
  slow_probe.super_admin = super_admin
}

///|
pub impl @port.PermissionProvider for SlowPerms with fn get_permissions(
  _self,
  _login_id,
  _device,
  extra,
) {
  slow_probe.calls += 1
  slow_probe.extras.push(extra)
  @async.sleep(20)
  slow_probe.perms
}

///|
pub impl @port.PermissionProvider for SlowPerms with fn get_roles(
  _self,
  _login_id,
  _device,
  extra,
) {
  slow_probe.calls += 1
  slow_probe.extras.push(extra)
  @async.sleep(20)
  slow_probe.roles
}

///|
pub impl @port.PermissionProvider for SlowPerms with fn is_super_admin(
  _self,
  _login_id,
  _device,
  extra,
) {
  slow_probe.calls += 1
  slow_probe.extras.push(extra)
  @async.sleep(20)
  slow_probe.super_admin
}

///|
pub extend SlowPerms with @port.PermissionProvider::{
  get_permissions,
  get_roles,
  is_super_admin,
}

///|
fn slow_grant_auth(
  config : @app.TokenConfig,
) -> @app.TokenAuth[@mem.MemoryStore, SlowPerms] {
  @app.TokenAuth::new(
    "grant-slow",
    config,
    @mem.MemoryStore::new("grant-slow"),
    SlowPerms:: {},
    @style.opaque_style(),
  )
}

///|
async fn concurrent_access(
  auth : @app.TokenAuth[@mem.MemoryStore, SlowPerms],
  token : String,
) -> Array[Bool] {
  let results : Array[Bool] = []
  @async.with_task_group() <| group => {
    for i in 0..<8 {
      group.spawn_bg() <| () => {
        if i % 2 == 0 {
          results.push(auth.has_permission(token, ["user:info"]))
        } else {
          results.push(auth.has_role(token, ["user:role"]))
        }
      }
    }
  }
  results
}

///|
async test "A59 同一会话首次并发请求合并取数：8 路只问业务一轮" {
  // 不注入假时钟：本用例会挂起等慢供数，其它用例临时改了全局时钟再还原也不会把会话熬过期
  reset_slow_probe(["user:info"], ["user", "user:role"], false)
  let auth = slow_grant_auth(@app.TokenConfig::default())
  let t = auth.login("u1", device="pc").token
  let results = concurrent_access(auth, t)
  assert_eq(results.length(), 8)
  for ok in results {
    assert_true(ok)
  }
  // 三个供数方法各一次；不是 8 路各问一轮的 24 次
  assert_eq(slow_probe.calls, 3)
  // 回填之后继续吃快照，不再问业务
  assert_true(auth.has_permission(t, ["user:info"]))
  assert_eq(slow_probe.calls, 3)
  // 作废快照进入下一窗口：再并发 8 路仍只合并成一轮取数
  assert_eq(auth.invalidate_grants("u1"), 1)
  slow_probe.calls = 0
  let next = concurrent_access(auth, t)
  assert_eq(next.length(), 8)
  for ok in next {
    assert_true(ok)
  }
  assert_eq(slow_probe.calls, 3)
}

///|
struct GrantClock {
  mut ms : Int64
}

///|
let grant_clock : GrantClock = { ms: 9_900_000L }

///|
async test "A60 快照到期即进入新窗口：过期后重新取数一轮" {
  grant_clock.ms = 9_900_000L
  @port.set_clock(Some(fn() { grant_clock.ms }))
  reset_probe(["user:info"], ["user"], false)
  let cfg = @app.TokenConfig::default()
  cfg.timeout = @port.Duration::from_hours(1L)
  let auth = grant_auth_with(cfg)
  let t = auth.login("u1", device="pc").token
  assert_true(auth.has_permission(t, ["user:info"]))
  assert_eq(probe.calls, 3)
  // 滑动续期把会话到期点推后（快照 TTL 不跟着搬，仍按建快照时的到期点算）
  grant_clock.ms += 1_800_000L
  auth.check_login(t) |> ignore
  assert_eq(probe.calls, 3)
  // 越过旧快照到期点（t0+1h+5m 保留窗）但会话经续期仍有效：新窗口重新取一轮
  grant_clock.ms += 2_100_000L
  assert_true(auth.has_permission(t, ["user:info"]))
  assert_eq(probe.calls, 6)
  @port.set_clock(None)
}
