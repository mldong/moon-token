///|
/// 重负载压测组（2026-12-18 起）：把并发规模从几十路上推到 256–1024 路，
/// 后端仍用真 FileStore（真写盘、真 flush 串行闸、真 reopen 复核）。
/// 判据只钉可验证事实：零错误、上限成立、终态与重开后一致；耗时只打印、不设闸
/// （CI 机器快慢不一，断言必须与时间无关）。

///|
struct HeavyPerms {}

///|
let heavy_perm_calls : @ref.Ref[Int32] = @ref.Ref(0)

///|
pub impl @port.PermissionProvider for HeavyPerms with fn get_permissions(
  _self,
  _login_id,
  _device,
  _extra,
) {
  heavy_perm_calls.val += 1
  @async.sleep(5)
  ["user:info"]
}

///|
pub impl @port.PermissionProvider for HeavyPerms with fn get_roles(
  _self,
  _login_id,
  _device,
  _extra,
) {
  heavy_perm_calls.val += 1
  ["user"]
}

///|
pub impl @port.PermissionProvider for HeavyPerms with fn is_super_admin(
  _self,
  _login_id,
  _device,
  _extra,
) {
  heavy_perm_calls.val += 1
  false
}

///|
pub extend HeavyPerms with @port.PermissionProvider::{
  get_permissions,
  get_roles,
  is_super_admin,
}

///|
async fn heavy_dir(prefix : String) -> String {
  @fs.tmpdir(prefix~) catch {
    error => fail("tmpdir: " + error.to_string())
  }
}

///|
async fn heavy_auth(
  realm : String,
  dir : String,
  tune : (@app.TokenConfig) -> Unit,
) -> (@file.FileStore, @app.TokenAuth[@file.FileStore, HeavyPerms]) {
  let store = @file.FileStore::open(realm, dir) catch {
    error => fail("open: " + error.message())
  }
  let cfg = @app.TokenConfig::default()
  tune(cfg)
  let auth = @app.TokenAuth::new(
    realm,
    cfg,
    store,
    HeavyPerms::{ },
    @style.opaque_style(),
  )
  (store, auth)
}

///|
fn not_login_code_of(err : @port.TokenError) -> Int32 {
  match err {
    @port.NotLogin(reason) => reason.code()
    _ => -1
  }
}

///|
async fn access_failure_code(
  auth : @app.TokenAuth[@file.FileStore, HeavyPerms],
  token : String,
) -> Int32 {
  try {
    auth.check_login(token) |> ignore
    -1
  } catch {
    err => not_login_code_of(err)
  }
}

///|
async test "HEAVY1 512 路×4 轮混合状态机：零存储错、上限成立、重开一致" {
  let dir = heavy_dir("mt-heavy-mix.")
  defer @fs.rmdir(dir, recursive=true)
  let (store, auth) = heavy_auth("heavy-mix", dir, fn(cfg) {
    cfg.max_sessions = 8
    cfg.renewal = @port.IdleMark
    cfg.active_timeout = @port.Duration::from_hours(1L)
    cfg.renew_min_interval = @port.Duration::from_millis(0L)
  })
  let tokens : Array[String] = []
  let refreshes : Array[String] = []
  let errors : Array[String] = []
  let started = @port.now_ms()
  @async.with_task_group() <| group => {
    for i in 0..<512 {
      let n = i
      group.spawn_bg() <| () => {
        for round in 0..<4 {
          let user = "hu" + ((n + round * 7) % 16).to_string()
          let device = "d" + (n % 8).to_string()
          let kind = (n + round) % 6
          let base = n * 9 + round * 5
          if kind <= 1 {
            try {
              let res = auth.login(user, device~)
              tokens.push(res.token)
              refreshes.push(res.refresh_token)
            } catch {
              err => errors.push("login: " + err.message())
            }
          } else if kind == 2 {
            let len = refreshes.length()
            if len > 0 {
              let rt = refreshes[base % len]
              try {
                let next = auth.rotate(rt)
                tokens.push(next.token)
                refreshes.push(next.refresh_token)
              } catch {
                @port.NotLogin(_) => ()
                err => errors.push("rotate: " + err.message())
              }
            }
          } else if kind == 3 {
            let len = tokens.length()
            if len > 0 {
              let tok = tokens[base % len]
              try auth.check_login(tok) |> ignore catch {
                @port.NotLogin(_) => ()
                err => errors.push("check: " + err.message())
              }
            }
          } else if kind == 4 {
            let len = tokens.length()
            if len > 0 {
              let tok = tokens[base % len]
              auth.update_token_session(tok, "k", Some("v")) catch {
                @port.NotLogin(_) => ()
                err => errors.push("attrs: " + err.message())
              }
            }
          } else {
            let len = tokens.length()
            if len > 0 {
              let tok = tokens[base % len]
              try {
                if n % 2 == 0 {
                  auth.logout(tok)
                } else {
                  auth.kickout_token(tok) |> ignore
                }
              } catch {
                @port.NotLogin(_) => ()
                err => errors.push("end: " + err.message())
              }
            }
          }
        }
      }
    }
  }
  let elapsed = @port.now_ms() - started
  println("HEAVY1 512×4 混合状态机耗时 ms=" + elapsed.to_string())
  assert_eq(errors, [])
  assert_true(tokens.length() >= 256)
  for u in 0..<16 {
    let user = "hu" + u.to_string()
    let list = auth.get_token_list_by_login_id(user) catch {
      err => fail("list: " + err.message())
    }
    assert_true(list.length() <= 8)
  }
  // 重开实例复核：在线列表一致、在线 token 仍可登录、不在线 token 的快照已清
  let reopened_store = @file.FileStore::open("heavy-mix", dir) catch {
    error => fail("reopen: " + error.message())
  }
  let cfg2 = @app.TokenConfig::default()
  cfg2.max_sessions = 8
  cfg2.renewal = @port.IdleMark
  cfg2.active_timeout = @port.Duration::from_hours(1L)
  cfg2.renew_min_interval = @port.Duration::from_millis(0L)
  let reopened = @app.TokenAuth::new(
    "heavy-mix",
    cfg2,
    reopened_store,
    HeavyPerms::{ },
    @style.opaque_style(),
  )
  let keys = @port.KeySpace::of("heavy-mix")
  for u in 0..<16 {
    let user = "hu" + u.to_string()
    let live = reopened.get_token_list_by_login_id(user) catch {
      err => fail("reopen list: " + err.message())
    }
    assert_true(live.length() <= 8)
    for info in live {
      assert_eq(reopened.check_login(info.token), user)
    }
  }
  for tok in tokens {
    let alive = reopened.is_login(tok)
    if !alive {
      let grant = reopened_store.get(keys.grants(tok)) catch {
        err => fail("get grant: " + err.message())
      }
      assert_true(grant is None)
    }
  }
  ignore(store)
}

///|
async test "HEAVY2 512 路并发 Supersede 登录同一账号：恰一枚存活、其余精确报被顶" {
  let dir = heavy_dir("mt-heavy-super.")
  defer @fs.rmdir(dir, recursive=true)
  let (_, auth) = heavy_auth("heavy-super", dir, fn(cfg) {
    cfg.concurrent = @port.Supersede
  })
  let results : Array[@app.LoginResult] = []
  let errors : Array[String] = []
  let started = @port.now_ms()
  @async.with_task_group() <| group => {
    for i in 0..<512 {
      let n = i
      group.spawn_bg() <| () => {
        results.push(auth.login("hu1", device="d" + (n % 16).to_string())) catch {
          err => errors.push(err.message())
        }
      }
    }
  }
  let elapsed = @port.now_ms() - started
  println("HEAVY2 Supersede 512 路耗时 ms=" + elapsed.to_string())
  assert_eq(errors, [])
  assert_eq(results.length(), 512)
  let active = auth.get_token_list_by_login_id("hu1")
  assert_eq(active.length(), 1)
  let winner = active[0].token
  let mut winners = 0
  let mut superseded = 0
  for r in results {
    if r.token == winner {
      winners += 1
      assert_eq(auth.check_login(r.token), "hu1")
    } else {
      assert_eq(
        access_failure_code(auth, r.token),
        @port.SupersededByLogin.code(),
      )
      superseded += 1
    }
  }
  assert_eq(winners, 1)
  assert_eq(superseded, 511)
}

///|
async test "HEAVY3 1024 路权限并发：每令牌每窗口只问业务一轮、落盘可复用" {
  let dir = heavy_dir("mt-heavy-perm.")
  defer @fs.rmdir(dir, recursive=true)
  let (_, auth) = heavy_auth("heavy-perm", dir, fn(cfg) { ignore(cfg) })
  let tokens : Array[String] = []
  for i in 0..<32 {
    tokens.push(auth.login("hp" + i.to_string(), device="pc").token)
  }
  heavy_perm_calls.val = 0
  let errors : Array[String] = []
  let outcomes : Array[Bool] = []
  let started = @port.now_ms()
  @async.with_task_group() <| group => {
    for i in 0..<32 {
      let token = tokens[i]
      for _ in 0..<32 {
        group.spawn_bg() <| () => {
          outcomes.push(auth.has_permission(token, ["user:info"])) catch {
            err => errors.push(err.message())
          }
        }
      }
    }
  }
  let elapsed = @port.now_ms() - started
  println("HEAVY3 权限 1024 路耗时 ms=" + elapsed.to_string())
  assert_eq(errors, [])
  assert_eq(outcomes.length(), 1024)
  assert_eq(outcomes.filter(ok => ok).length(), 1024)
  // 32 个令牌各一轮（每轮三个供数方法）
  assert_eq(heavy_perm_calls.val, 96)
  // 重开实例：快照已落盘，不再问业务
  let reopened_store = @file.FileStore::open("heavy-perm", dir) catch {
    error => fail("reopen: " + error.message())
  }
  let cfg2 = @app.TokenConfig::default()
  let reopened = @app.TokenAuth::new(
    "heavy-perm",
    cfg2,
    reopened_store,
    HeavyPerms::{ },
    @style.opaque_style(),
  )
  heavy_perm_calls.val = 0
  assert_true(reopened.has_permission(tokens[0], ["user:info"]))
  assert_eq(heavy_perm_calls.val, 0)
}

///|
async test "HEAVY4 256 路续期与并发注销竞争：终态确定、重开不复活" {
  let dir = heavy_dir("mt-heavy-race.")
  defer @fs.rmdir(dir, recursive=true)
  let (_, auth) = heavy_auth("heavy-race", dir, fn(cfg) {
    cfg.renewal = @port.IdleMark
    cfg.active_timeout = @port.Duration::from_hours(1L)
    cfg.renew_min_interval = @port.Duration::from_millis(0L)
  })
  let t = auth.login("hr1", device="pc").token
  let errors : Array[String] = []
  let dead_reads : @ref.Ref[Int32] = @ref.Ref(0)
  let started = @port.now_ms()
  @async.with_task_group() <| group => {
    for i in 0..<256 {
      let n = i
      group.spawn_bg() <| () => {
        // 前 128 路先续期再注销，后 128 路先注销再读：逼出注销与续期写盘的真实交错
        if n < 128 {
          try auth.check_login(t) |> ignore catch {
            @port.NotLogin(_) => dead_reads.val += 1
            err => errors.push("check: " + err.message())
          }
          auth.logout(t)
        } else {
          auth.logout(t)
          try auth.check_login(t) |> ignore catch {
            @port.NotLogin(_) => dead_reads.val += 1
            err => errors.push("check2: " + err.message())
          }
        }
      }
    }
  }
  let elapsed = @port.now_ms() - started
  println(
    "HEAVY4 续期×注销竞争耗时 ms=" +
    elapsed.to_string() +
    " 死读=" +
    dead_reads.val.to_string(),
  )
  assert_eq(errors, [])
  assert_true(dead_reads.val >= 1)
  // 全部任务都调过 logout：终态必须是已注销（不存在"注销后又被续期写回复活"）
  assert_eq(access_failure_code(auth, t), @port.UnknownToken.code())
  // 重开实例：仍是注销态，且账号在线列表为空
  let reopened_store = @file.FileStore::open("heavy-race", dir) catch {
    error => fail("reopen: " + error.message())
  }
  let cfg2 = @app.TokenConfig::default()
  cfg2.renewal = @port.IdleMark
  cfg2.active_timeout = @port.Duration::from_hours(1L)
  cfg2.renew_min_interval = @port.Duration::from_millis(0L)
  let reopened = @app.TokenAuth::new(
    "heavy-race",
    cfg2,
    reopened_store,
    HeavyPerms::{ },
    @style.opaque_style(),
  )
  assert_eq(access_failure_code(reopened, t), @port.UnknownToken.code())
  assert_eq(reopened.get_token_list_by_login_id("hr1").length(), 0)
}
