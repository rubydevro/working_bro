# frozen_string_literal: true

module WorkingBro
  module Scripts
    ENQUEUE = <<~LUA
      if redis.call("EXISTS", KEYS[1]) == 1 then
        return 0
      end

      local state = "ready"
      redis.call("HSET", KEYS[1],
        "jid", ARGV[1],
        "class", ARGV[2],
        "display_class", ARGV[10],
        "args", ARGV[3],
        "queue", ARGV[4],
        "state", state,
        "created_at", ARGV[5],
        "updated_at", ARGV[5],
        "max_retries", ARGV[7],
        "retry_count", "0",
        "reservation_count", "0",
        "crash_count", "0",
        "expires_at", ARGV[8])

      redis.call("SADD", KEYS[3], ARGV[4])
      redis.call("ZADD", KEYS[7], ARGV[5], ARGV[10])

      if tonumber(ARGV[6]) > tonumber(ARGV[5]) then
        state = "scheduled"
        redis.call("HSET", KEYS[1], "state", state, "scheduled_at", ARGV[6])
        redis.call("ZADD", KEYS[4], ARGV[6], ARGV[1])
        redis.call("ZADD", ARGV[11] .. "index:scheduled:class:" .. ARGV[10], ARGV[6], ARGV[1])
      else
        redis.call("LPUSH", KEYS[2], ARGV[1])
        redis.call("ZADD", ARGV[11] .. "index:ready:queue:" .. ARGV[4] .. ":class:" .. ARGV[10], ARGV[5], ARGV[1])
      end

      redis.call("XADD", KEYS[5], "MAXLEN", "~", "100000", "*",
        "type", state, "jid", ARGV[1], "queue", ARGV[4], "at", ARGV[5])
      redis.call("HINCRBY", KEYS[6], "enqueued", 1)
      redis.call("EXPIRE", KEYS[6], ARGV[9])
      return 1
    LUA

    RESERVE = <<~LUA
      if redis.call("SISMEMBER", KEYS[3], ARGV[1]) == 1 then
        return nil
      end

      local jid = nil
      local job_key = nil
      for _ = 1, 10 do
        jid = redis.call("RPOP", KEYS[1])
        if not jid then
          return nil
        end
        job_key = ARGV[6] .. "job:" .. jid
        if redis.call("EXISTS", job_key) == 1 then
          break
        end
        jid = nil
      end
      if not jid then
        return nil
      end

      local display_class = redis.call("HGET", job_key, "display_class") or
        redis.call("HGET", job_key, "class")
      redis.call("ZREM", ARGV[6] .. "index:ready:queue:" .. ARGV[1] .. ":class:" .. display_class, jid)
      redis.call("ZADD", ARGV[6] .. "index:busy:class:" .. display_class, ARGV[5], jid)
      redis.call("LPUSH", KEYS[2], jid)
      local reservation_count = redis.call("HINCRBY", job_key, "reservation_count", 1)
      local attempt_key = ARGV[6] .. "attempt:" .. ARGV[3]
      redis.call("HSET", attempt_key,
        "attempt_id", ARGV[3],
        "jid", jid,
        "process_id", ARGV[2],
        "queue", ARGV[1],
        "token", ARGV[4],
        "state", "reserved",
        "reserved_at", ARGV[5],
        "reservation_number", reservation_count)
      redis.call("RPUSH", ARGV[6] .. "job_attempts:" .. jid, ARGV[3])
      redis.call("HSET", job_key,
        "state", "reserved",
        "current_attempt", ARGV[3],
        "current_token", ARGV[4],
        "process_id", ARGV[2],
        "reserved_at", ARGV[5],
        "updated_at", ARGV[5])
      redis.call("XADD", KEYS[4], "MAXLEN", "~", "100000", "*",
        "type", "reserved", "jid", jid, "attempt_id", ARGV[3],
        "process_id", ARGV[2], "queue", ARGV[1], "at", ARGV[5])
      return {jid, redis.call("HGET", job_key, "class"), redis.call("HGET", job_key, "args"),
        ARGV[3], ARGV[4], redis.call("HGET", job_key, "max_retries"),
        redis.call("HGET", job_key, "expires_at")}
    LUA

    ACK = <<~LUA
      local job_key = ARGV[5] .. "job:" .. ARGV[1]
      local attempt_key = ARGV[5] .. "attempt:" .. ARGV[2]
      if redis.call("HGET", job_key, "current_attempt") ~= ARGV[2] or
         redis.call("HGET", attempt_key, "token") ~= ARGV[3] then
        return 0
      end

      redis.call("LREM", KEYS[1], 1, ARGV[1])
      local display_class = redis.call("HGET", job_key, "display_class") or
        redis.call("HGET", job_key, "class")
      redis.call("ZREM", ARGV[5] .. "index:busy:class:" .. display_class, ARGV[1])
      redis.call("HSET", job_key,
        "state", "succeeded", "finished_at", ARGV[4], "updated_at", ARGV[4])
      redis.call("HDEL", job_key, "current_attempt", "current_token", "process_id")
      redis.call("HSET", attempt_key,
        "state", "succeeded", "finished_at", ARGV[4])
      redis.call("EXPIRE", job_key, ARGV[6])
      redis.call("EXPIRE", attempt_key, ARGV[6])
      redis.call("EXPIRE", ARGV[5] .. "job_attempts:" .. ARGV[1], ARGV[6])
      redis.call("XADD", KEYS[2], "MAXLEN", "~", "100000", "*",
        "type", "succeeded", "jid", ARGV[1], "attempt_id", ARGV[2], "at", ARGV[4])
      redis.call("HINCRBY", KEYS[3], "success", 1)
      redis.call("EXPIRE", KEYS[3], ARGV[6])
      return 1
    LUA

    FAIL = <<~LUA
      local job_key = ARGV[9] .. "job:" .. ARGV[1]
      local attempt_key = ARGV[9] .. "attempt:" .. ARGV[2]
      if redis.call("HGET", job_key, "current_attempt") ~= ARGV[2] or
         redis.call("HGET", attempt_key, "token") ~= ARGV[3] then
        return {"stale"}
      end

      redis.call("LREM", KEYS[1], 1, ARGV[1])
      local display_class = redis.call("HGET", job_key, "display_class") or
        redis.call("HGET", job_key, "class")
      redis.call("ZREM", ARGV[9] .. "index:busy:class:" .. display_class, ARGV[1])
      local retry_count = redis.call("HINCRBY", job_key, "retry_count", 1)
      local max_retries = tonumber(redis.call("HGET", job_key, "max_retries") or "0")
      redis.call("HSET", attempt_key,
        "state", "failed", "finished_at", ARGV[4],
        "error_class", ARGV[5], "error_message", ARGV[6])
      redis.call("HSET", job_key,
        "error_class", ARGV[5], "error_message", ARGV[6],
        "updated_at", ARGV[4])
      redis.call("HDEL", job_key, "current_attempt", "current_token", "process_id")
      redis.call("HINCRBY", KEYS[5], "failure", 1)
      redis.call("EXPIRE", KEYS[5], ARGV[10])

      if retry_count <= max_retries then
        redis.call("HSET", job_key, "state", "retry_wait", "retry_at", ARGV[7])
        redis.call("ZADD", KEYS[2], ARGV[7], ARGV[1])
        redis.call("ZADD", ARGV[9] .. "index:retries:class:" .. display_class, ARGV[7], ARGV[1])
        redis.call("XADD", KEYS[4], "MAXLEN", "~", "100000", "*",
          "type", "retry_wait", "jid", ARGV[1], "attempt_id", ARGV[2],
          "retry_count", retry_count, "at", ARGV[4])
        return {"retry_wait", tostring(retry_count)}
      else
        redis.call("HSET", job_key, "state", "dead", "died_at", ARGV[4])
        redis.call("ZADD", KEYS[3], ARGV[4], ARGV[1])
        redis.call("ZADD", ARGV[9] .. "index:dead:class:" .. display_class, ARGV[4], ARGV[1])
        redis.call("EXPIRE", attempt_key, ARGV[10])
        redis.call("XADD", KEYS[4], "MAXLEN", "~", "100000", "*",
          "type", "dead", "jid", ARGV[1], "attempt_id", ARGV[2],
          "retry_count", retry_count, "at", ARGV[4])
        return {"dead", tostring(retry_count)}
      end
    LUA

    PROMOTE = <<~LUA
      local jobs = redis.call("ZRANGEBYSCORE", KEYS[1], "-inf", ARGV[1], "LIMIT", 0, ARGV[2])
      local promoted = 0
      for _, jid in ipairs(jobs) do
        if redis.call("ZREM", KEYS[1], jid) == 1 then
          local job_key = ARGV[3] .. "job:" .. jid
          if redis.call("EXISTS", job_key) == 1 then
            local queue = redis.call("HGET", job_key, "queue")
            local display_class = redis.call("HGET", job_key, "display_class") or
              redis.call("HGET", job_key, "class")
            local previous_state = redis.call("HGET", job_key, "state")
            if previous_state == "scheduled" then
              redis.call("ZREM", ARGV[3] .. "index:scheduled:class:" .. display_class, jid)
            elseif previous_state == "retry_wait" then
              redis.call("ZREM", ARGV[3] .. "index:retries:class:" .. display_class, jid)
            end
            local expires_at = tonumber(redis.call("HGET", job_key, "expires_at") or "0")
            if expires_at > 0 and expires_at <= tonumber(ARGV[1]) then
              redis.call("HSET", job_key, "state", "expired", "updated_at", ARGV[1])
              redis.call("XADD", KEYS[2], "MAXLEN", "~", "100000", "*",
                "type", "expired", "jid", jid, "queue", queue, "at", ARGV[1])
            else
              redis.call("LPUSH", ARGV[3] .. "queue:" .. queue, jid)
              redis.call("ZADD", ARGV[3] .. "index:ready:queue:" .. queue .. ":class:" .. display_class, ARGV[1], jid)
              redis.call("HSET", job_key, "state", "ready", "updated_at", ARGV[1])
              redis.call("XADD", KEYS[2], "MAXLEN", "~", "100000", "*",
                "type", "ready", "jid", jid, "queue", queue, "at", ARGV[1])
            end
            promoted = promoted + 1
          end
        end
      end
      return promoted
    LUA

    RECOVER = <<~LUA
      local score = redis.call("ZSCORE", KEYS[1], ARGV[1])
      if not score or tonumber(score) > tonumber(ARGV[2]) then
        return {0, 0}
      end

      local recovered = 0
      local poisoned = 0
      for _ = 1, tonumber(ARGV[3]) do
        local jid = redis.call("RPOP", KEYS[2])
        if not jid then break end
        local job_key = ARGV[4] .. "job:" .. jid
        if redis.call("EXISTS", job_key) == 1 then
          local attempt_id = redis.call("HGET", job_key, "current_attempt")
          local attempt_key = ARGV[4] .. "attempt:" .. (attempt_id or "")
          local crashes = redis.call("HINCRBY", job_key, "crash_count", 1)
          local queue = redis.call("HGET", job_key, "queue")
          local display_class = redis.call("HGET", job_key, "display_class") or
            redis.call("HGET", job_key, "class")
          redis.call("ZREM", ARGV[4] .. "index:busy:class:" .. display_class, jid)
          if attempt_id then
            redis.call("HSET", attempt_key, "state", "orphaned", "finished_at", ARGV[5])
          end
          redis.call("HDEL", job_key, "current_attempt", "current_token", "process_id")
          if crashes >= tonumber(ARGV[6]) then
            redis.call("HSET", job_key, "state", "dead", "died_at", ARGV[5],
              "error_class", "WorkingBro::PoisonJob",
              "error_message", "job exceeded orphan recovery limit")
            redis.call("ZADD", KEYS[3], ARGV[5], jid)
            redis.call("ZADD", ARGV[4] .. "index:dead:class:" .. display_class, ARGV[5], jid)
            redis.call("XADD", KEYS[4], "MAXLEN", "~", "100000", "*",
              "type", "poisoned", "jid", jid, "attempt_id", attempt_id or "",
              "process_id", ARGV[1], "at", ARGV[5])
            poisoned = poisoned + 1
          else
            redis.call("LPUSH", ARGV[4] .. "queue:" .. queue, jid)
            redis.call("ZADD", ARGV[4] .. "index:ready:queue:" .. queue .. ":class:" .. display_class, ARGV[5], jid)
            redis.call("HSET", job_key, "state", "ready", "updated_at", ARGV[5])
            redis.call("XADD", KEYS[4], "MAXLEN", "~", "100000", "*",
              "type", "recovered", "jid", jid, "attempt_id", attempt_id or "",
              "process_id", ARGV[1], "queue", queue, "at", ARGV[5])
            recovered = recovered + 1
          end
        end
      end

      if redis.call("LLEN", KEYS[2]) == 0 then
        redis.call("DEL", KEYS[2], ARGV[4] .. "process:" .. ARGV[1])
        redis.call("ZREM", KEYS[1], ARGV[1])
      end
      return {recovered, poisoned}
    LUA
  end
end
