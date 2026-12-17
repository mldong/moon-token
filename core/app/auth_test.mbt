///|
/// A 系列（A1–A30、A40–A43、A45–A63）：打在**应用层用例**上——async + 内存适配器 + 注入时钟。
/// A31–A39 与 A44 在同目录 `grants_test.mbt`（授权快照与供数端口那一组），编号接续不重号。
/// 黑盒测试档（`*_test.mbt`）：只有它才吃 moon.pkg 里 `for "test"` 的 import
/// （白盒档的生成驱动找不到 `moonbitlang/async`，实测 `Error [4020]`），
/// 所以包内符号一律显式 `@app.` 限定，免 `test_unqualified_package` 警告。
/// 假权限端口 `FixedPerms` 同时是"第三方可实现这套 trait"的活证据。
struct FakeClock {
  mut ms : Int64
}

///|
let clock : FakeClock = { ms: 1_000_000L, }

///|
fn advance(ms : Int64) -> Unit {
  clock.ms += ms
}

///|
fn now_ms() -> Int64 {
  clock.ms
}

///|
struct FixedPerms {
  permissions : Array[String]
  roles : Array[String]
}

///|
pub impl @port.PermissionProvider for FixedPerms with fn get_permissions(
  self,
  _login_id,
  _device,
  _extra,
) {
  self.permissions
}

///|
pub impl @port.PermissionProvider for FixedPerms with fn get_roles(
  self,
  _login_id,
  _device,
  _extra,
) {
  self.roles
}

///|
pub impl @port.PermissionProvider for FixedPerms with fn is_super_admin(
  _self,
  _login_id,
  _device,
  _extra,
) {
  false
}

///|
pub extend FixedPerms with @port.PermissionProvider::{
  get_permissions,
  get_roles,
  is_super_admin,
}

///|
fn new_auth(
  realm : String,
  config : @app.TokenConfig,
  granted : Array[String],
  roles : Array[String],
) -> @app.TokenAuth[@mem.MemoryStore, FixedPerms] {
  @port.set_clock(Some(fn() { now_ms() }))
  let p : FixedPerms = { permissions: granted, roles, }
  @app.TokenAuth::new(
    realm,
    config,
    @mem.MemoryStore::new(realm),
    p,
    @style.opaque_style(),
  )
}

///|
fn standard() -> @app.TokenAuth[@mem.MemoryStore, FixedPerms] {
  new_auth("user", @app.TokenConfig::default(), ["user:info", "user:list"], [
    "admin",
  ])
}

///|
/// 把错误读成一个整数：负向用例据此**精确**断言（只断言"报错了"不算数）
fn code_of(err : @port.TokenError) -> Int {
  match err {
    @port.NotLogin(reason) => reason.code()
    @port.NotPermission(_) => 100
    @port.NotRole(_) => 101
    @port.Disabled(_, _) => 102
    @port.InvalidInput(_) => 103
    @port.Store(_) => 104
  }
}

///|
async fn access_code(
  auth : @app.TokenAuth[@mem.MemoryStore, FixedPerms],
  token : String,
) -> Int {
  try {
    auth.check_login(token) |> ignore
    -1
  } catch {
    err => code_of(err)
  }
}

///|
fn str_or(value : String?, fallback : String) -> String {
  match value {
    None => fallback
    Some(v) => v
  }
}

///|
async test "A1 正向：login 后 check_login 拿回 login_id" {
  let auth = standard()
  let result = auth.login("u1", device="pc")
  assert_eq(result.login_id, "u1")
  assert_true(!result.reused)
  assert_true(!result.token.is_empty())
  assert_eq(auth.check_login(result.token), "u1")
}

///|
async test "A2 负向：空 token 报 AbsentToken" {
  let auth = standard()
  assert_eq(access_code(auth, ""), @port.AbsentToken.code())
  assert_eq(access_code(auth, "   "), @port.AbsentToken.code())
}

///|
async test "A3 负向：伪造 token 报 UnknownToken" {
  let auth = standard()
  auth.login("u1", device="pc") |> ignore
  assert_eq(access_code(auth, "not-a-real-token"), @port.UnknownToken.code())
}

///|
async test "A4 负向：过签发时效报 SessionExpired" {
  let auth = standard()
  let result = auth.login("u1", device="pc")
  advance(auth.config.timeout_ms() + 1L)
  assert_eq(access_code(auth, result.token), @port.SessionExpired.code())
}

///|
async test "A5 负向：被踢方拿到 KickedOut 而不是笼统未登录" {
  let auth = standard()
  let result = auth.login("u1", device="pc")
  assert_eq(auth.kickout("u1"), 1)
  assert_eq(access_code(auth, result.token), @port.KickedOut.code())
}

///|
async test "A6 负向：被顶方拿到 SupersededByLogin" {
  let auth = standard()
  let old = auth.login("u1", device="pc")
  assert_eq(auth.supersede("u1"), 1)
  assert_eq(access_code(auth, old.token), @port.SupersededByLogin.code())
}

///|
async test "A7 保留窗关上后不再报墓碑原因，而是 UnknownToken（状态不堆积）" {
  let auth = standard()
  let result = auth.login("u1", device="pc")
  auth.kickout("u1") |> ignore
  advance(auth.config.kick_grace_ms() + 1L)
  assert_eq(access_code(auth, result.token), @port.UnknownToken.code())
}

///|
async test "A8 封禁：报 Disabled，解禁与到期自动失效都恢复" {
  let auth = standard()
  let result = auth.login("u1", device="pc")
  auth.disable("u1", @port.Duration::from_minutes(10L), reason="违规")
  assert_eq(access_code(auth, result.token), 102)
  assert_true(auth.is_disabled("u1"))
  auth.undo_disable("u1")
  assert_true(!auth.is_disabled("u1"))
  assert_eq(access_code(auth, result.token), -1)
  auth.disable("u1", @port.Duration::from_minutes(5L))
  advance(6L * 60_000L)
  assert_true(!auth.is_disabled("u1"))
}

///|
async test "A9 多 realm 隔离：user 的 token 在 admin 实例下不认" {
  let user_auth = standard()
  let admin_auth = new_auth("admin", @app.TokenConfig::default(), [], [])
  let result = user_auth.login("u1", device="pc")
  assert_eq(access_code(admin_auth, result.token), @port.UnknownToken.code())
  assert_eq(user_auth.check_login(result.token), "u1")
}

///|
async test "A10 权限与角色：AND/OR 判定与缺失项报错" {
  let auth = standard()
  let result = auth.login("u1", device="pc")
  assert_true(auth.has_permission(result.token, ["user:info"]))
  assert_true(!auth.has_permission(result.token, ["user:info", "user:write"]))
  assert_true(
    auth.has_permission(
      result.token,
      ["user:write", "user:list"],
      mode=@port.Or,
    ),
  )
  let perm_code = try {
    auth.check_permission(result.token, ["user:write"])
    -1
  } catch {
    err => code_of(err)
  }
  assert_eq(perm_code, 100)
  assert_true(auth.has_role(result.token, ["admin"]))
  let role_code = try {
    auth.check_role(result.token, ["ops"])
    -1
  } catch {
    err => code_of(err)
  }
  assert_eq(role_code, 101)
}

///|
async test "A11 在线列表只列 Active 且未过期的会话" {
  let auth = standard()
  let a = auth.login("u1", device="pc")
  auth.login("u1", device="mobile") |> ignore
  assert_eq(auth.get_token_list_by_login_id("u1").length(), 2)
  auth.kickout("u1", device="mobile") |> ignore
  let after = auth.get_token_list_by_login_id("u1")
  assert_eq(after.length(), 1)
  assert_eq(after[0].token, a.token)
  let devices = auth.get_device_list("u1")
  assert_eq(devices, ["pc"])
}

///|
async test "A12 sweep 回收过期条目并返回条数（内存不泄漏）" {
  let auth = standard()
  auth.login("u1", device="pc") |> ignore
  assert_eq(auth.sweep(), 0)
  advance(auth.config.timeout_ms() + 1L)
  assert_true(auth.sweep() >= 1)
  assert_eq(auth.sweep(), 0)
}

///|
async test "A13 注销漏斗：T 键删 + 反查族摘除 + 绑定的 refresh 一并失效" {
  let auth = standard()
  let result = auth.login("u1", device="pc")
  auth.logout(result.token)
  assert_eq(access_code(auth, result.token), @port.UnknownToken.code())
  assert_eq(auth.get_token_list_by_login_id("u1").length(), 0)
  let rotate_code = try {
    auth.rotate(result.refresh_token) |> ignore
    -1
  } catch {
    err => code_of(err)
  }
  assert_eq(rotate_code, @port.RefreshInvalid.code())
}

///|
async test "A14 rotate 正向：整对换新，旧 access 立即失效" {
  let auth = standard()
  let first = auth.login("u1", device="pc")
  let second = auth.rotate(first.refresh_token)
  assert_true(second.token != first.token)
  assert_true(!second.refresh_token.is_empty())
  assert_eq(auth.check_login(second.token), "u1")
  assert_eq(access_code(auth, first.token), @port.UnknownToken.code())
}

///|
async test "A15 rotate 重放被拒，空串同样被拒" {
  let auth = standard()
  let first = auth.login("u1", device="pc")
  auth.rotate(first.refresh_token) |> ignore
  let replay = try {
    auth.rotate(first.refresh_token) |> ignore
    -1
  } catch {
    err => code_of(err)
  }
  assert_eq(replay, @port.RefreshInvalid.code())
  let empty = try {
    auth.rotate("") |> ignore
    -1
  } catch {
    err => code_of(err)
  }
  assert_eq(empty, @port.RefreshInvalid.code())
}

///|
async test "A16 rotate 不校验绑定 access 存活：access 自然过期后仍能续命" {
  let auth = standard()
  let first = auth.login("u1", device="pc")
  // 闲置到 access 自然过期（refresh 30d 远长于 access 6h）
  advance(auth.config.timeout_ms() + 1L)
  assert_eq(access_code(auth, first.token), @port.SessionExpired.code())
  let second = auth.rotate(first.refresh_token)
  assert_eq(auth.check_login(second.token), "u1")
}

///|
async test "A17 事件：事实点各发一次、落库后才发、listener 抛错不带崩主流程" {
  let auth = standard()
  let seen : Array[Int] = []
  // 第二个 listener 故意抛错：主流程结果不能因观察者而变
  auth.on_event(ev => seen.push(ev.event_type.code()))
  auth.on_event(_ev => raise @port.Store("listener 故意炸"))
  let result = auth.login("u1", device="pc")
  assert_eq(seen, [@event.LoggedIn.code()])
  auth.kickout("u1") |> ignore
  auth.disable("u1", @port.Duration::from_minutes(1L))
  auth.undo_disable("u1")
  let second = auth.login("u1", device="pc")
  // kickout 已把这枚摘出族，logout_by_id 只该数到重新登录的那一枚
  assert_eq(auth.logout_by_id("u1"), 1)
  assert_true(seen.contains(@event.Kicked.code()))
  assert_true(seen.contains(@event.Disabled.code()))
  assert_true(seen.contains(@event.Enabled.code()))
  assert_true(seen.contains(@event.LoggedOut.code()))
  assert_eq(auth.listener_count(), 2)
  assert_eq(access_code(auth, result.token), @port.KickedOut.code())
  assert_eq(access_code(auth, second.token), @port.UnknownToken.code())
}

///|
async test "A18 会话读写：账号级与令牌级属性回读一致，None 即删" {
  let auth = standard()
  let result = auth.login("u1", device="pc")
  auth.update_account_session("u1", "dept", Some("rd"))
  auth.update_token_session(result.token, "ip", Some("10.0.0.1"))
  match auth.get_account_session("u1") {
    None => fail("账号级会话没落住")
    Some(r) => assert_eq(str_or(r.attrs.get("dept"), ""), "rd")
  }
  match auth.get_token_session(result.token) {
    None => fail("令牌级会话没落住")
    Some(session) => assert_eq(str_or(session.extra("ip"), ""), "10.0.0.1")
  }
  auth.update_account_session("u1", "dept", None)
  match auth.get_account_session("u1") {
    None => ()
    Some(r) => assert_true(r.attrs.get("dept") is None)
  }
  let bad_key = try {
    auth.update_token_session(result.token, "", Some("x"))
    -1
  } catch {
    err => code_of(err)
  }
  assert_eq(bad_key, 103)
}

///|
async test "A19 熵源三态：同种子可复现、异种子不可预测、形状校验兜住" {
  let seed = b"0123456789abcdef0123456789abcdef"
  let a = @style.opaque_style_with_seed(seed)
  let b = @style.opaque_style_with_seed(seed)
  assert_eq((a.generate)(), (b.generate)())
  let c = @style.opaque_style_with_seed(b"fedcba9876543210fedcba9876543210")
  assert_true((a.generate)() != (c.generate)())
  let via_host = @style.opaque_style_with(fn() { seed })
  assert_true((via_host.verify_shape)((via_host.generate)()))
  assert_true(!(a.verify_shape)("short"))
  assert_true(!(a.verify_shape)((a.generate)() + "x"))
  // 默认档必须走平台熵：连续两次签发不同（wasm 档实测有熵；无熵档构造即 abort）
  let auth = standard()
  let one = auth.login("u1", device="pc")
  let two = auth.login("u1", device="mobile")
  assert_true(one.token != two.token)
}

///|
async test "A20 续期节流：窗内不写后端，出窗才把到期点往前推" {
  let auth = standard()
  let result = auth.login("u1", device="pc")
  let issued = result.expire_at
  auth.check_login(result.token) |> ignore
  match auth.get_token_session(result.token) {
    None => fail("会话不该消失")
    Some(session) => assert_eq(session.expire_at(), issued)
  }
  advance(auth.config.renew_min_interval_ms() + 1L)
  auth.check_login(result.token) |> ignore
  match auth.get_token_session(result.token) {
    None => fail("会话不该消失")
    Some(session) => assert_true(session.expire_at() > issued)
  }
}

///|
async test "A21 正向：max_sessions 超限按登录时刻剔最老（默认 Logout 档）" {
  let cfg = @app.TokenConfig::default()
  cfg.max_sessions = 2
  let auth = new_auth("user", cfg, [], [])
  let first = auth.login("u1", device="d1")
  advance(1_000L)
  let second = auth.login("u1", device="d2")
  advance(1_000L)
  let third = auth.login("u1", device="d3")
  // 签第三枚时活成员 2+1>2 ⇒ 最早那枚被注销：读作 UnknownToken（当作没登录过）
  assert_eq(access_code(auth, first.token), @port.UnknownToken.code())
  assert_eq(access_code(auth, second.token), -1)
  assert_eq(access_code(auth, third.token), -1)
  assert_eq((auth.get_token_list_by_login_id("u1")).length(), 2)
}

///|
async test "A22 overflow_exit 三档：被剔方读到的原因各不相同" {
  let a = @app.TokenConfig::default()
  a.max_sessions = 1
  a.overflow_exit = @port.Logout
  let auth_a = new_auth("r1", a, [], [])
  let old_a = auth_a.login("u1", device="d1")
  advance(10L)
  auth_a.login("u1", device="d2") |> ignore
  assert_eq(access_code(auth_a, old_a.token), @port.UnknownToken.code())

  let b = @app.TokenConfig::default()
  b.max_sessions = 1
  b.overflow_exit = @port.Kick
  let auth_b = new_auth("r2", b, [], [])
  let old_b = auth_b.login("u1", device="d1")
  advance(10L)
  auth_b.login("u1", device="d2") |> ignore
  assert_eq(access_code(auth_b, old_b.token), @port.KickedOut.code())

  let c = @app.TokenConfig::default()
  c.max_sessions = 1
  c.overflow_exit = @port.Supersede
  let auth_c = new_auth("r3", c, [], [])
  let old_c = auth_c.login("u1", device="d1")
  advance(10L)
  auth_c.login("u1", device="d2") |> ignore
  assert_eq(access_code(auth_c, old_c.token), @port.SupersededByLogin.code())
}

///|
async test "A23 回归：Shared 复用同 token 不新增成员，故不触发上限；跨设备仍受上限" {
  let cfg = @app.TokenConfig::default()
  cfg.concurrent = @port.Shared
  cfg.max_sessions = 2
  let auth = new_auth("user", cfg, [], [])
  let one = auth.login("u1", device="d1")
  let again = auth.login("u1", device="d1")
  assert_eq(one.token, again.token)
  assert_true(again.reused)
  assert_eq((auth.get_token_list_by_login_id("u1")).length(), 1)
  advance(10L)
  auth.login("u1", device="d2") |> ignore
  advance(10L)
  let third = auth.login("u1", device="d3")
  // 现在才真的超限（d1 那枚最老）
  assert_eq(access_code(auth, one.token), @port.UnknownToken.code())
  assert_eq(access_code(auth, third.token), -1)
}

///|
async test "A24 族成员带登录时刻；旧串缺 lt 解出 0 而不是整条拒读" {
  let fam = @domain.AccountFamily::empty("u1")
  fam.add_member(@port.Device::of("pc"), "t-1", 9_000L, 1_500L) |> ignore
  // 线格式字段名是契约：成员条目里必须带键 `lt`。载荷套了两层转义，
  // 所以逐层解开比断言字面量稳（比 `"lt=1500"` 会因转义假红，比数反斜杠更难读）
  let outer = match @port.decode_record(fam.payload()) {
    None => fail("族载荷解不开")
    Some(map) => map
  }
  let rows = @port.decode_list(str_or(outer.get("members"), ""))
  assert_eq(rows.length(), 1)
  let row = match @port.decode_record(rows[0]) {
    None => fail("成员条目解不开")
    Some(map) => map
  }
  assert_eq(@port.record_field_or(row, "lt", ""), "1500")
  match @domain.AccountFamily::parse("u1", fam.payload()) {
    None => fail("族记录往返失败")
    Some(copy) => assert_eq((copy.members())[0].login_time, 1_500L)
  }
  // 手工造一条升级前的旧串（成员里没有 lt）：必须还能解，缺的字段走默认值
  let legacy_member = @port.encode_record([
    ("d", "pc"),
    ("t", "t-1"),
    ("e", "9000"),
  ])
  let legacy = @port.encode_record([
    ("login", "u1"),
    ("ver", "1"),
    ("members", @port.encode_list([legacy_member])),
  ])
  match @domain.AccountFamily::parse("u1", legacy) {
    None => fail("旧串应能解出，不能因为多个新字段就把整条族拒掉")
    Some(old) => assert_eq((old.members())[0].login_time, 0L)
  }
}

///|
async test "A25 在线枚举：登录时刻反序 + 游标翻页不重不漏 + 条件过滤" {
  let auth = standard()
  let t1 = auth.login("u1", device="pc")
  advance(10L)
  let t2 = auth.login("u2", device="pc")
  advance(10L)
  let t3 = auth.login("u1", device="pad")
  let page = auth.list_online(@port.SessionFilter::all(), "", 2)
  assert_eq(page.items.length(), 2)
  assert_eq((page.items)[0].token, t3.token)
  assert_eq((page.items)[1].token, t2.token)
  assert_true(!(page.next_cursor).is_empty())
  let page2 = auth.list_online(@port.SessionFilter::all(), page.next_cursor, 2)
  assert_eq(page2.items.length(), 1)
  assert_eq((page2.items)[0].token, t1.token)
  assert_eq(page2.next_cursor, "")
  // 精确条件：只看 u1
  let only = auth.list_online(@port.SessionFilter::make("u1", ""), "", 10)
  assert_eq(only.items.length(), 2)
  for item in only.items {
    assert_eq(item.login_id, "u1")
  }
  // 详情批量取：顺序一致且都能读到
  let rows = auth.load_online(page)
  assert_eq(rows.length(), 2)
  for row in rows {
    match row.session {
      None => fail("三条刚签的会话不该读不到")
      Some(record) => assert_true(!(record.login_id).is_empty())
    }
  }
}

///|
async test "A26 索引落后于事实时：load_online 交回 None，不返回错数据" {
  let auth = standard()
  auth.login("u1", device="pc") |> ignore
  let stale = @port.SessionPage::make(
    [@port.SessionListing::make("no-such-token", "u1", "pc", 1L, 9_000L)],
    "",
  )
  let rows = auth.load_online(stale)
  assert_eq(rows.length(), 1)
  assert_true((rows[0].session) is None)
}

///|
async test "A27 回归：账号会话每次写推版本；族空后 TTL 有下限不再永不过期" {
  let auth = standard()
  let login = auth.login("u1", device="pc")
  auth.update_account_session("u1", "theme", Some("dark"))
  match auth.get_account_session("u1") {
    None => fail("刚写完就读不到")
    Some(r) => assert_eq(r.version, 1L)
  }
  auth.update_account_session("u1", "theme", Some("light"))
  match auth.get_account_session("u1") {
    None => fail("第二次写读不到")
    Some(r) => assert_eq(r.version, 2L)
  }
  // 注销干净 ⇒ 族空 ⇒ 旧公式 max_expire()=0＝永不过期，这条键会永远漏在库里
  auth.logout(login.token)
  auth.update_account_session("u1", "lang", Some("zh"))
  advance(31L * 24L * 3600L * 1000L)
  assert_true(auth.get_account_session("u1") is None)
}

///|
async test "A28 封禁记录带操作人与创建时刻" {
  let auth = standard()
  auth.disable(
    "u1",
    @port.Duration::from_millis(60_000L),
    reason="违规",
    operator="admin-7",
  )
  match auth.ban_of("u1") {
    None => fail("应读到封禁")
    Some(ban) => {
      assert_eq(ban.operator, "admin-7")
      assert_eq(ban.created_at, now_ms())
      assert_eq(ban.reason, "违规")
    }
  }
  // 不传操作人的老写法仍要能编译并解出空串（向后兼容）
  auth.disable("u2", @port.Duration::from_millis(60_000L))
  match auth.ban_of("u2") {
    None => fail("u2 应被封禁")
    Some(ban) => assert_eq(ban.operator, "")
  }
}

///|
async test "A29 回归：显式 sweep 之后，刚过时效的会话仍报 SessionExpired 而不是 UnknownToken" {
  let cfg = @app.TokenConfig::default()
  cfg.timeout = @port.Duration::from_millis(1_000L)
  cfg.kick_grace = @port.Duration::from_millis(5_000L)
  let auth = new_auth("user", cfg, [], [])
  let login = auth.login("u1", device="pc")
  advance(2_000L)
  // 过时效但仍在保留窗内：`T:` 键的 TTL 含保留窗，所以 sweep 不该把它连键删掉
  auth.sweep() |> ignore
  assert_eq(access_code(auth, login.token), @port.SessionExpired.code())
}

///|
async test "A30 Shared 复用同 token 会刷新登录序：上限剔的是久没复登的那台" {
  let cfg = @app.TokenConfig::default()
  cfg.concurrent = @port.Shared
  cfg.max_sessions = 2
  let auth = new_auth("user", cfg, [], [])
  let old = auth.login("u1", device="d1")
  advance(10L)
  let mid = auth.login("u1", device="d2")
  advance(10L)
  // d1 天天复登：复用同一枚 token，但登录序必须回到队尾
  let again = auth.login("u1", device="d1")
  assert_eq(again.token, old.token)
  assert_true(again.reused)
  advance(10L)
  let third = auth.login("u1", device="d3")
  // 2 个活成员 + 新签 1 > 2 ⇒ 剔最老的：是久没动静的 d2，不是天天复登的 d1
  assert_eq(access_code(auth, mid.token), @port.UnknownToken.code())
  assert_eq(access_code(auth, again.token), -1)
  assert_eq(access_code(auth, third.token), -1)
}

///|
async test "A40 滑动续期把族 A: 一起续上：反向操作够得着还在用的会话" {
  let auth = standard()
  let issued = auth.login("u1", device="pc")
  advance(auth.config.renew_min_interval_ms() + 1L)
  auth.check_login(issued.token) |> ignore
  // 推到"原始到期点之后 30 秒"：会话自己被续到了 签发+61s+6h，仍然活着；
  // 而族键的 TTL 是成员 e 的最大值，续期若不把它一起搬，反查索引此刻已经读不到这枚会话
  advance(issued.expire_at - now_ms() + 30_000L)
  assert_true(auth.is_login(issued.token))
  // 反向操作走的是 A:：索引没跟着续就只能读到"这个账号没有会话"，踢人静默成功 0 枚
  assert_eq(auth.kickout("u1"), 1)
  assert_eq(access_code(auth, issued.token), @port.KickedOut.code())
}

///|
async test "A41 IdleMark 档：常访问的会话不因活跃时效被熬死，真闲置才判 ActiveTimeout" {
  let cfg = @app.TokenConfig::default()
  cfg.renewal = @port.IdleMark
  cfg.active_timeout = @port.Duration::from_minutes(30L)
  cfg.timeout = @port.Duration::from_hours(6L)
  let auth = new_auth("idle", cfg, [], [])
  let t = auth.login("u1", device="pc").token
  advance(20L * 60_000L)
  assert_eq(access_code(auth, t), -1)
  advance(20L * 60_000L)
  // 两次访问各隔 20 分钟，谁都没闲置满 30 分钟 ⇒ 会话必须还活着。
  // 该档若从不把 last_active 写回，这里就退化成"自签发起 30 分钟"的固定死线
  assert_eq(access_code(auth, t), -1)
  // 负向：真闲置满 30 分钟，仍要精确报活跃过期，不能因为"一直有人来"就不判
  advance(31L * 60_000L)
  assert_eq(access_code(auth, t), @port.ActiveTimeout.code())
}

///|
async test "A42 反查索引落后于会话时，续期把它补回来（T: 权威、A: 可自愈）" {
  let cfg = @app.TokenConfig::default()
  cfg.renew_min_interval = @port.Duration::from_secs(1L)
  let store = @mem.MemoryStore::new("selfheal")
  @port.set_clock(Some(fn() { now_ms() }))
  let p : FixedPerms = { permissions: [], roles: [] }
  let auth = @app.TokenAuth::new(
    "selfheal",
    cfg,
    store,
    p,
    @style.opaque_style(),
  )
  let r = auth.login("u1", device="pc")
  advance(2_000L)
  auth.check_login(r.token) |> ignore
  assert_eq(auth.kickout("u1"), 1)
  // 模拟"索引掉了但会话还在"：后端被清过、或 Redis 侧那条反查落后于事实
  advance(2_000L)
  let alive = auth.login("u2", device="pc")
  store.del([@port.KeySpace::of("selfheal").family("u2")])
  assert_eq(auth.kickout("u2"), 0)
  // 下一次真续期必须把自己补回族里：反向操作不该因为索引缺了一行就永久够不着这枚会话
  advance(2_000L)
  auth.check_login(alive.token) |> ignore
  assert_eq(auth.kickout("u2"), 1)
  assert_eq(access_code(auth, alive.token), @port.KickedOut.code())
}

///|
/// A43 的探针：把内存适配器包一层，只数"这枚会话的 `T:` 键被读了几次"。
/// 存在理由：适配层的合同句是"一次受保护请求只做一次 `T:` 读"，而这条**只数 SPI 次数测不出来**——
/// 授权快照命中与否，不影响会话本身被读几遍。盯键名的话也不用给键分类，
/// 测试先把要盯的那一个键名塞进探针即可。
struct StoreReadProbe {
  mut token_reads : Int
  mut watched : String
}

///|
let sprobe : StoreReadProbe = { token_reads: 0, watched: "", }

///|
pub(all) struct ReadCountStore {
  inner : @mem.MemoryStore
}

///|
pub impl @port.TokenStore for ReadCountStore with fn get(self, key) {
  if key == sprobe.watched {
    sprobe.token_reads += 1
  } else {
    ()
  }
  self.inner.get(key)
}

///|
pub impl @port.TokenStore for ReadCountStore with fn set(self, key, payload, expire_at) {
  self.inner.set(key, payload, expire_at)
}

///|
pub impl @port.TokenStore for ReadCountStore with fn del(self, keys) {
  self.inner.del(keys)
}

///|
pub impl @port.TokenStore for ReadCountStore with fn get_and_del(self, key) {
  self.inner.get_and_del(key)
}

///|
pub impl @port.TokenStore for ReadCountStore with fn apply(self, patch) {
  self.inner.apply(patch)
}

///|
pub impl @port.TokenStore for ReadCountStore with fn sweep(self, now) {
  self.inner.sweep(now)
}

///|
pub impl @port.TokenStore for ReadCountStore with fn get_many(self, keys) {
  self.inner.get_many(keys)
}

///|
pub impl @port.TokenStore for ReadCountStore with fn list_sessions(
  self,
  filter,
  cursor,
  limit,
) {
  self.inner.list_sessions(filter, cursor, limit)
}

///|
pub extend ReadCountStore with @port.TokenStore::{
  get,
  set,
  del,
  get_and_del,
  apply,
  sweep,
  get_many,
  list_sessions,
}

///|
async test "A43 一次鉴权只做一次 T: 读：authenticate 不重复读同一枚会话" {
  @port.set_clock(Some(fn() { now_ms() }))
  let p : FixedPerms = { permissions: ["user:info"], roles: [] }
  let auth = @app.TokenAuth::new(
    "cnt",
    @app.TokenConfig::default(),
    ReadCountStore::{ inner: @mem.MemoryStore::new("cnt") },
    p,
    @style.opaque_style(),
  )
  let t = auth.login("u1", device="pc").token
  sprobe.watched = "cnt:T:" + t
  sprobe.token_reads = 0
  auth.authenticate(t) |> ignore
  // 判身份要读一次会话，取授权快照与超管位不该再把同一枚会话读第二遍
  assert_eq(sprobe.token_reads, 1)
  sprobe.token_reads = 0
  auth.has_permission(t, ["user:info"]) |> ignore
  assert_eq(sprobe.token_reads, 1)
}

///|
async test "A45 按枚踢：同账号同设备的另一枚不受影响，在线列表只少这一条" {
  let auth = standard()
  let keep = auth.login("u1", device="pc")
  let drop = auth.login("u1", device="pc")
  assert_eq(auth.get_token_list_by_login_id("u1").length(), 2)
  assert_eq(auth.kickout_token(drop.token), 1)
  assert_eq(access_code(auth, drop.token), @port.KickedOut.code())
  assert_eq(auth.check_login(keep.token), "u1")
  assert_true(auth.has_permission(keep.token, ["user:info"]))
  let after = auth.get_token_list_by_login_id("u1")
  assert_eq(after.length(), 1)
  assert_eq(after[0].token, keep.token)
}

///|
async test "A46 对照：kickout(login_id, device) 仍是账号+设备粒度，同设备两枚一起掉" {
  let auth = standard()
  let first = auth.login("u2", device="pc").token
  let second = auth.login("u2", device="pc").token
  assert_eq(auth.kickout("u2", device="pc"), 2)
  assert_eq(access_code(auth, first), @port.KickedOut.code())
  assert_eq(access_code(auth, second), @port.KickedOut.code())
}

///|
async test "A47 幂等：查无此枚与二次踢都返 0、不重发事件；按枚那一发带真 device" {
  let auth = standard()
  let seen : Array[String] = []
  auth.on_event(ev => seen.push("\{ev.event_type.code()}:\{ev.device}"))
  let keep = auth.login("u3", device="pad").token
  let drop = auth.login("u3", device="pad").token
  assert_eq(auth.kickout_token(""), 0)
  assert_eq(auth.kickout_token("not-a-real-token"), 0)
  // 空跑一条事件都不发：此刻只有那两次登录的记录
  assert_eq(seen.length(), 2)
  assert_eq(auth.kickout_token(drop), 1)
  assert_eq(seen[2], "3:pad")
  // 二次踢不报错、不重发，也不把保留窗再往后搬一次
  assert_eq(auth.kickout_token(drop), 0)
  assert_eq(seen.length(), 3)
  assert_eq(auth.kickout_token(keep), 1)
  assert_eq(access_code(auth, keep), @port.KickedOut.code())
  assert_eq(auth.get_token_list_by_login_id("u3").length(), 0)
}

///|
async test "A48 按枚踢把绑定的 refresh 一起作废，另一枚的 refresh 照样能轮转" {
  let auth = standard()
  let keep = auth.login("u4", device="pc")
  let drop = auth.login("u4", device="pc")
  assert_eq(auth.kickout_token(drop.token), 1)
  let code = try {
    auth.rotate(drop.refresh_token) |> ignore
    -1
  } catch {
    err => code_of(err)
  }
  assert_eq(code, @port.RefreshInvalid.code())
  let next = auth.rotate(keep.refresh_token)
  assert_eq(auth.check_login(next.token), "u4")
  // 整对轮转：旧 access 同时失效，但这与另一枚被踢无关
  assert_eq(access_code(auth, keep.token), @port.UnknownToken.code())
}

///|
async test "A49 摘族成员：保留窗内的墓碑不占 max_sessions 名额（kickout 与 kickout_token 都摘）" {
  let cfg = @app.TokenConfig::default()
  cfg.max_sessions = 2
  cfg.overflow_exit = @port.Kick
  let auth = new_auth("cap", cfg, [], [])
  let first = auth.login("u1", device="d1")
  advance(10L)
  let second = auth.login("u1", device="d2")
  advance(10L)
  assert_eq(auth.kickout_token(second.token), 1)
  let third = auth.login("u1", device="d3")
  // 族里只剩 1 个活成员，加新签正好 2 ⇒ 不该触发上限淘汰
  assert_eq(access_code(auth, first.token), -1)
  assert_eq(access_code(auth, third.token), -1)
  assert_eq(access_code(auth, second.token), @port.KickedOut.code())
  // 批量 kickout 走同一条 ForgetTokens：墓碑同样不占名额，最老那枚不被上限剔掉
  let other = new_auth("cap2", cfg, [], [])
  let oldest = other.login("u1", device="d1")
  advance(10L)
  let kicked = other.login("u1", device="d2")
  advance(10L)
  assert_eq(other.kickout("u1", device="d2"), 1)
  advance(10L)
  let newest = other.login("u1", device="d3")
  assert_eq(access_code(other, oldest.token), -1)
  assert_eq(access_code(other, newest.token), -1)
  assert_eq(access_code(other, kicked.token), @port.KickedOut.code())
}

///|
async fn refresh_code(
  auth : @app.TokenAuth[@mem.MemoryStore, FixedPerms],
  refresh : String,
) -> Int {
  try {
    let fresh = auth.rotate(refresh)
    auth.check_login(fresh.token) |> ignore
    -1
  } catch {
    err => code_of(err)
  }
}

///|
async test "A50 批量注销撤销每个设备的 refresh" {
  let auth = standard()
  let pc = auth.login("u1", device="pc")
  let phone = auth.login("u1", device="phone")
  assert_eq(auth.logout_by_id("u1"), 2)
  assert_eq(access_code(auth, pc.token), @port.UnknownToken.code())
  assert_eq(access_code(auth, phone.token), @port.UnknownToken.code())
  assert_eq(refresh_code(auth, pc.refresh_token), @port.RefreshInvalid.code())
  assert_eq(refresh_code(auth, phone.refresh_token), @port.RefreshInvalid.code())
  assert_eq(auth.logout_by_id("u1"), 0)
}

///|
async test "A51 按设备注销不撤销其它设备的 refresh" {
  let auth = standard()
  let pc = auth.login("u1", device="pc")
  let phone = auth.login("u1", device="phone")
  assert_eq(auth.logout_by_id("u1", device="pc"), 1)
  assert_eq(refresh_code(auth, pc.refresh_token), @port.RefreshInvalid.code())
  assert_eq(auth.check_login(phone.token), "u1")
  assert_eq(refresh_code(auth, phone.refresh_token), -1)
}

///|
async test "A52 批量踢人联动撤销 refresh 且保留设备边界" {
  let auth = standard()
  let pc1 = auth.login("u1", device="pc")
  let pc2 = auth.login("u1", device="pc")
  let phone = auth.login("u1", device="phone")
  assert_eq(auth.kickout("u1", device="pc"), 2)
  for token in [pc1.token, pc2.token] {
    assert_eq(access_code(auth, token), @port.KickedOut.code())
  }
  for refresh in [pc1.refresh_token, pc2.refresh_token] {
    assert_eq(refresh_code(auth, refresh), @port.RefreshInvalid.code())
  }
  assert_eq(auth.check_login(phone.token), "u1")
  let next = auth.rotate(phone.refresh_token)
  auth.kickout("u1") |> ignore
  assert_eq(refresh_code(auth, next.refresh_token), @port.RefreshInvalid.code())
}

///|
async test "A53 顶下线和 Supersede 登录都撤销旧 refresh" {
  let auth = standard()
  let old = auth.login("u1", device="pc")
  auth.supersede("u1") |> ignore
  assert_eq(access_code(auth, old.token), @port.SupersededByLogin.code())
  assert_eq(refresh_code(auth, old.refresh_token), @port.RefreshInvalid.code())
  let cfg = @app.TokenConfig::default()
  cfg.concurrent = @port.Supersede
  let replacement = new_auth("replace", cfg, [], [])
  let first = replacement.login("u1", device="pc")
  let second = replacement.login("u1", device="phone")
  assert_eq(refresh_code(replacement, first.refresh_token), @port.RefreshInvalid.code())
  assert_eq(replacement.check_login(second.token), "u1")
}

///|
async test "A54 Shared 踢人后回退新签仍复用且不超上限" {
  let cfg = @app.TokenConfig::default()
  cfg.concurrent = @port.Shared
  cfg.max_sessions = 1
  let auth = new_auth("shared-kick", cfg, [], [])
  auth.login("u1", device="pc") |> ignore
  auth.kickout("u1") |> ignore
  let first = auth.login("u1", device="pc")
  assert_false(first.reused)
  for _ in 0..<3 {
    let next = auth.login("u1", device="pc")
    assert_true(next.reused)
    assert_eq(next.token, first.token)
    assert_eq(auth.get_token_list_by_login_id("u1").length(), 1)
  }
  assert_eq(auth.check_login(first.token), "u1")
}

///|
async test "A55 Shared 丢失会话回退必须重新计算其它设备的上限" {
  let cfg = @app.TokenConfig::default()
  cfg.concurrent = @port.Shared
  cfg.max_sessions = 2
  let auth = new_auth("shared-missing", cfg, [], [])
  let missing = auth.login("u1", device="pc")
  let oldest = auth.login("u1", device="phone")
  auth.store.del([@port.KeySpace::of("shared-missing").token(missing.token)])
  cfg.max_sessions = 1
  let fresh = auth.login("u1", device="pc")
  assert_false(fresh.reused)
  assert_eq(auth.get_token_list_by_login_id("u1").length(), 1)
  assert_eq(access_code(auth, oldest.token), @port.UnknownToken.code())
  assert_eq(auth.check_login(fresh.token), "u1")
}

///|
async test "A56 续期后 sweep 仍保留 SessionExpired 的反馈窗口" {
  let cfg = @app.TokenConfig::default()
  cfg.timeout = @port.Duration::from_secs(10L)
  cfg.kick_grace = @port.Duration::from_secs(30L)
  cfg.renew_min_interval = @port.Duration::from_secs(1L)
  let auth = new_auth("grace", cfg, [], [])
  let control = auth.login("control")
  let renewed = auth.login("renewed")
  advance(2_000L)
  assert_eq(auth.check_login(renewed.token), "renewed")
  advance(10_001L)
  assert_eq(access_code(auth, renewed.token), @port.SessionExpired.code())
  auth.sweep() |> ignore
  assert_eq(access_code(auth, control.token), @port.SessionExpired.code())
  assert_eq(access_code(auth, renewed.token), @port.SessionExpired.code())
  advance(30_000L)
  auth.sweep() |> ignore
  assert_eq(access_code(auth, renewed.token), @port.UnknownToken.code())
}

///|
async test "A57 在线详情丢弃取页后被踢和过期的会话" {
  let cfg = @app.TokenConfig::default()
  cfg.timeout = @port.Duration::from_secs(10L)
  let auth = new_auth("online-live", cfg, [], [])
  let keep = auth.login("keep")
  let drop = auth.login("drop")
  let page = auth.list_online(@port.SessionFilter::all(), "", 10)
  auth.kickout("drop") |> ignore
  let rows = auth.load_online(page)
  assert_eq(rows.length(), 2)
  for row in rows {
    if row.listing.token == keep.token {
      assert_true(row.session is Some(_))
    } else {
      assert_eq(row.listing.token, drop.token)
      assert_true(row.session is None)
    }
  }
  advance(10_001L)
  for row in auth.load_online(page) {
    assert_true(row.session is None)
  }
}

///|
async test "A58 空字符串权限和角色要求不是空清单" {
  let auth = standard()
  let token = auth.login("u1").token
  assert_false(auth.has_permission(token, [""], mode=@port.And))
  assert_false(auth.has_role(token, [""], mode=@port.And))
  let reason = try {
    auth.check_permission(token, ["", "missing"], mode=@port.And)
    "allowed"
  } catch {
    err => err.message()
  }
  assert_eq(reason, "no permission: ")
}
///|
async test "A61 批量踢/顶幂等：不改写墓碑原因、不重发事件、不重置保留窗" {
  let auth = standard()
  let seen : Array[Int] = []
  auth.on_event(ev => seen.push(ev.event_type.code()))
  let t = auth.login("u1", device="pc")
  assert_eq(seen.length(), 1)
  assert_eq(auth.kickout("u1"), 1)
  assert_eq(seen.length(), 2)
  advance(auth.config.kick_grace_ms() - 1_000L)
  assert_eq(auth.kickout("u1"), 0)
  assert_eq(auth.supersede("u1"), 0)
  assert_eq(seen.length(), 2)
  assert_eq(auth.logout_by_id("u1"), 0)
  assert_eq(seen.length(), 2)
  assert_eq(access_code(auth, t.token), @port.KickedOut.code())
  // 没被重写 deadline：再过 2s 越窗就回收成 UnknownToken
  advance(2_001L)
  assert_eq(access_code(auth, t.token), @port.UnknownToken.code())
  // 后续 Supersede 登录也不得把 Kicked 墓碑改写成 SupersededByLogin
  let cfg = @app.TokenConfig::default()
  cfg.concurrent = @port.Supersede
  let rep = new_auth("post-kick", cfg, [], [])
  let old = rep.login("u1", device="pc")
  assert_eq(rep.kickout("u1"), 1)
  let fresh = rep.login("u1", device="phone")
  assert_eq(access_code(rep, old.token), @port.KickedOut.code())
  assert_eq(access_code(rep, fresh.token), -1)
}

///|
async test "A62 Supersede 连续登录后族成员有界，旧墓碑保持原原因" {
  let cfg = @app.TokenConfig::default()
  cfg.concurrent = @port.Supersede
  let auth = new_auth("sup-bound", cfg, [], [])
  let first = auth.login("u1", device="pc")
  for _ in 0..<5 {
    advance(10L)
    auth.login("u1", device="pc") |> ignore
  }
  assert_eq(auth.store.load_family("u1").members.length(), 1)
  assert_eq(auth.get_token_list_by_login_id("u1").length(), 1)
  assert_eq(access_code(auth, first.token), @port.SupersededByLogin.code())
}

///|
async test "A63 对已踢墓碑按账号注销不误发 LoggedOut、不改写原因" {
  let auth = standard()
  let t = auth.login("u1", device="pc")
  auth.kickout("u1") |> ignore
  let seen : Array[Int] = []
  auth.on_event(ev => seen.push(ev.event_type.code()))
  assert_eq(auth.logout_by_id("u1"), 0)
  auth.logout(t.token)
  assert_eq(seen.length(), 0)
  assert_eq(access_code(auth, t.token), @port.KickedOut.code())
}
