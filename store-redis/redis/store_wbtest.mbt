///|
/// 白盒尺子：`framing_error_of` 必须同时认「顶层帧错」与「数组元素里的帧错」，
/// 且不把服务端 `-ERR` 误判成帧错（那是连接完好、命令失败）。
///
/// 这条钉的是 issue #2 复盘里的第 1 条：`read_array` 把每个元素的 `read_value()`
/// 结果直接 push，元素坏掉时顶层拿到的是 `Array([… Error(...) …])` 而不是 `Error`，
/// 只认顶层会让 `MGET`/`SCAN` 那一档重新退化成「值缺失」。
test "W1 framing_error_of 递归认帧错，服务端 -ERR 不算帧错" {
  let top : @redis_client.RedisValue = @redis_client.RedisValue::Error(
    "Connection closed",
  )
  assert_true(framing_error_of(top) is Some(_))
  let nested : @redis_client.RedisValue = @redis_client.RedisValue::Array([
    @redis_client.RedisValue::BulkString(Some("ok")),
    @redis_client.RedisValue::Error("Invalid bulk length: x"),
  ])
  assert_true(framing_error_of(nested) is Some(_))
  let server : @redis_client.RedisValue = @redis_client.RedisValue::Error(
    "ERR unknown command 'NOSUCH'",
  )
  assert_true(framing_error_of(server) is None)
  let plain : @redis_client.RedisValue = @redis_client.RedisValue::Array([
    @redis_client.RedisValue::BulkString(Some("a")),
  ])
  assert_true(framing_error_of(plain) is None)
}

///|
/// `replayable` 是白名单：没列出来的命令（含将来新增的非幂等命令）默认不重放。
/// 黑名单式写法（「除 get_and_del 外都重放」）会让 `INCR` 之类新命令静默获得重放权。
test "W2 replayable 白名单：只有列名的幂等命令与族 CAS 的 EVAL 允许重放" {
  assert_true(replayable(["GET", "k"]))
  assert_true(replayable(["SET", "k", "v"]))
  assert_true(replayable(["PING"]))
  assert_true(
    replayable(["EVAL", family_cas_script, "1", "k", "1", "", "x", "0"]),
  )
  assert_true(!replayable(["EVAL", get_and_del_script, "1", "k"]))
  assert_true(!replayable(["INCR", "k"]))
  assert_true(!replayable(["LPUSH", "k", "v"]))
  assert_true(!replayable([]))
}
