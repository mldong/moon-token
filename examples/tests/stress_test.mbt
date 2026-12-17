///|
/// 压测组：真 FileStore 后端上的高并发（几十到 256 路任务）不变量回归。
/// 与 C 系列（人造 YieldStore 放大交错）不同，这里用的是真实写盘后端，
/// 判据落在“读回/重开可验证”的事实上：权限每窗口一轮、上限成立、终止后快照清空。

///|
struct StressPermProbe {
  mut calls : Int32
}

///|
let stress_perm_probe : StressPermProbe = { calls: 0, }

///|
struct StressPerms {}

///|
pub impl @port.PermissionProvider for StressPerms with fn get_permissions(
  _self,
  _login_id,
  _device,
  _extra,
) {
  stress_perm_probe.calls += 1
  @async.sleep(2)
  ["user:info"]
}

///|
pub impl @port.PermissionProvider for StressPerms with fn get_roles(
  _self,
  _login_id,
  _device,
  _extra,
) {
  stress_perm_probe.calls += 1
  ["user"]
}

///|
pub impl @port.PermissionProvider for StressPerms with fn is_super_admin(
  _self,
  _login_id,
  _device,
  _extra,
) {
  stress_perm_probe.calls += 1
  false
}

///|
pub extend StressPerms with @port.PermissionProvider::{
  get_permissions,
  get_roles,
  is_super_admin,
}

///|
async test "STRESS 权限快照 256 路并发：每令牌每窗口只问业务一轮，作废后也一轮" {
  let dir = @fs.tmpdir(prefix="mt-stress-perm.") catch {
    error => fail("tmpdir: " + error.to_string())
  }
  defer @fs.rmdir(dir, recursive=true)
  let store = @file.FileStore::open("stress-perm", dir) catch {
    error => fail("open: " + error.message())
  }
  let cfg = @app.TokenConfig::default()
  let auth = @app.TokenAuth::new(
    "stress-perm",
    cfg,
    store,
    StressPerms::{ },
    @style.opaque_style(),
  )
  let tokens : Array[String] = []
  for i in 0..<8 {
    tokens.push(auth.login("sp" + i.to_string(), device="pc").token)
  }
  stress_perm_probe.calls = 0
  let errors : Array[String] = []
  let outcomes : Array[Bool] = []
  @async.with_task_group() <| group => {
    for i in 0..<8 {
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
  assert_eq(errors, [])
  assert_eq(outcomes.length(), 256)
  assert_eq(outcomes.filter(ok => ok).length(), 256)
  // 8 个令牌各一轮（每轮三个供数方法）
  assert_eq(stress_perm_probe.calls, 24)
  // 作废令牌 0 的快照后再并发 32 路：仍只问一轮
  stress_perm_probe.calls = 0
  auth.invalidate_grants("sp0") |> ignore
  let after : Array[Bool] = []
  @async.with_task_group() <| group => {
    for _ in 0..<32 {
      let token = tokens[0]
      group.spawn_bg() <| () => {
        after.push(auth.has_permission(token, ["user:info"])) catch {
          err => errors.push(err.message())
        }
      }
    }
  }
  assert_eq(errors, [])
  assert_eq(after.length(), 32)
  assert_eq(after.filter(ok => ok).length(), 32)
  assert_eq(stress_perm_probe.calls, 3)
  // 重开实例：快照已落盘，不再问业务
  let reopened_store = @file.FileStore::open("stress-perm", dir) catch {
    error => fail("reopen: " + error.message())
  }
  let reopened = @app.TokenAuth::new(
    "stress-perm",
    cfg,
    reopened_store,
    StressPerms::{ },
    @style.opaque_style(),
  )
  stress_perm_probe.calls = 0
  assert_true(reopened.has_permission(tokens[0], ["user:info"]))
  assert_eq(stress_perm_probe.calls, 0)
}

///|
async test "STRESS 混合并发状态机 32 路×4 轮：零存储错、上限成立、快照随终结清空" {
  let dir = @fs.tmpdir(prefix="mt-stress-mix.") catch {
    error => fail("tmpdir: " + error.to_string())
  }
  defer @fs.rmdir(dir, recursive=true)
  let store = @file.FileStore::open("stress-mix", dir) catch {
    error => fail("open: " + error.message())
  }
  let cfg = @app.TokenConfig::default()
  cfg.max_sessions = 4
  cfg.renewal = @port.IdleMark
  cfg.active_timeout = @port.Duration::from_hours(1L)
  cfg.renew_min_interval = @port.Duration::from_millis(0L)
  let auth = @app.TokenAuth::new(
    "stress-mix",
    cfg,
    store,
    StressPerms::{ },
    @style.opaque_style(),
  )
  let tokens : Array[String] = []
  let refreshes : Array[String] = []
  let errors : Array[String] = []
  @async.with_task_group() <| group => {
    for i in 0..<32 {
      let n = i
      group.spawn_bg() <| () => {
        for round in 0..<4 {
          let user = "su" + ((n + round * 3) % 4).to_string()
          let device = "d" + (n % 4).to_string()
          let kind = (n + round) % 6
          let base = n * 7 + round * 5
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
  assert_eq(errors, [])
  assert_true(tokens.length() >= 16)
  for u in 0..<4 {
    let user = "su" + u.to_string()
    let list = auth.get_token_list_by_login_id(user) catch {
      err => fail("list: " + err.message())
    }
    assert_true(list.length() <= 4)
  }
  // 重开实例复核：在线列表一致、在线 token 仍可登录、不在线 token 的快照已清
  let reopened_store = @file.FileStore::open("stress-mix", dir) catch {
    error => fail("reopen: " + error.message())
  }
  let reopened = @app.TokenAuth::new(
    "stress-mix",
    cfg,
    reopened_store,
    StressPerms::{ },
    @style.opaque_style(),
  )
  let keys = @port.KeySpace::of("stress-mix")
  for u in 0..<4 {
    let user = "su" + u.to_string()
    let live = reopened.get_token_list_by_login_id(user) catch {
      err => fail("reopen list: " + err.message())
    }
    assert_true(live.length() <= 4)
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
}
