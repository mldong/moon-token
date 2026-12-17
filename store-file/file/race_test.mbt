///|
/// FS16：并发 `set` 与原地改写补丁（`MarkStatus`）交错时，落盘必须是最终状态。
/// 内存版对 `Entry` 是原地改字段；若落盘一路在 `write_file` 挂起期间另一路原地改了
/// 同一个 `Entry`，落盘侧会在挂起后回写 persisted 时读到新值——盘上是旧载荷、镜像却记新值，
/// 下一路 flush 计算成“无变化”而跳过写盘，重开后数据退回旧状态。

///|
async test "FS16 并发 set 与 MarkStatus 交错：重开后盘上必须是最新状态" {
  let dir = @fs.tmpdir(prefix="mt-fs16.")
  defer @fs.rmdir(dir, recursive=true)
  let store = @file.FileStore::open("user", dir)
  let keys = @port.KeySpace::of("user")
  let key = keys.token("race")
  let deadline = FAR - 5_000L
  let errors : Array[String] = []
  @async.with_task_group() <| group => {
    group.spawn_bg() <| () => {
      store.set(key, session_payload("u1", FAR), FAR) catch {
        err => errors.push(err.message())
      }
    }
    group.spawn_bg() <| () => {
      store.apply(@port.MarkStatus(["race"], @port.Kicked, deadline)) catch {
        err => errors.push(err.message())
      }
    }
  }
  assert_eq(errors, [])
  let reopened = @file.FileStore::open("user", dir)
  let payload = reopened.get(key) catch {
    err => fail("reopen get failed: " + err.message())
  }
  match payload {
    None => fail("会话键在重开后不见了")
    Some(text) =>
      match @port.SessionRecord::decode(text) {
        None => fail("重开后的载荷解不开")
        Some(record) => {
          assert_true(record.status.same(@port.Kicked))
          assert_eq(record.expire_at, deadline)
        }
      }
  }
}
