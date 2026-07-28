# frozen_string_literal: true

module WorkingBro
  module Scripts
    ACQUIRE_COORDINATOR = <<~LUA
      local current = redis.call("GET", KEYS[1])
      if current == ARGV[1] then
        redis.call("PEXPIRE", KEYS[1], ARGV[3])
        return current
      end
      if current then
        return nil
      end

      local epoch = redis.call("INCR", KEYS[2])
      local token = ARGV[2] .. ":" .. epoch
      if redis.call("SET", KEYS[1], token, "NX", "PX", ARGV[3]) then
        return token
      end
      return nil
    LUA

    RELEASE_COORDINATOR = <<~LUA
      if redis.call("GET", KEYS[1]) == ARGV[1] then
        return redis.call("DEL", KEYS[1])
      end
      return 0
    LUA

    ENQUEUE = <<~LUA
      if redis.call("EXISTS", KEYS[1]) == 1 then
        if redis.call("HGET", KEYS[1], "enqueue_fingerprint") == ARGV[12] then
          return {2, ARGV[1]}
        end
        return {0, ""}
      end

      local active_jid = nil
      if ARGV[14] ~= "none" then
        active_jid = redis.call("GET", KEYS[8])
      end
      if active_jid then
        local active_state = redis.call("HGET", ARGV[11] .. "job:" .. active_jid, "state")
        if active_state == "ready" or active_state == "scheduled" or
           active_state == "reserved" or active_state == "retry_wait" then
          return {3, active_jid}
        end
        if redis.call("GET", KEYS[8]) == active_jid then
          redis.call("DEL", KEYS[8])
        end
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
        "ready_at", ARGV[5],
        "outbox_latency", ARGV[18],
        "updated_at", ARGV[5],
        "max_retries", ARGV[7],
        "retry_count", "0",
        "reservation_count", "0",
        "crash_count", "0",
        "total_crash_count", "0",
        "enqueue_fingerprint", ARGV[12],
        "unique_signature", ARGV[13],
        "unique_mode", ARGV[14],
        "unique_ttl", ARGV[15],
        "retry_deadline", ARGV[16],
        "backtrace_lines", ARGV[17],
        "expires_at", ARGV[8])

      redis.call("SADD", KEYS[3], ARGV[4])
      redis.call("ZADD", KEYS[7], ARGV[5], ARGV[10])
      if ARGV[14] ~= "none" then
        if tonumber(ARGV[15]) > 0 then
          redis.call("SET", KEYS[8], ARGV[1], "EX", ARGV[15])
        else
          redis.call("SET", KEYS[8], ARGV[1])
        end
      end

      if tonumber(ARGV[6]) > tonumber(ARGV[5]) then
        state = "scheduled"
        redis.call("HSET", KEYS[1], "state", state, "scheduled_at", ARGV[6])
        redis.call("HDEL", KEYS[1], "ready_at")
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
      return {1, ARGV[1]}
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
          local expires_at = tonumber(redis.call("HGET", job_key, "expires_at") or "0")
          if expires_at > 0 and expires_at <= tonumber(ARGV[5]) then
            local display_class = redis.call("HGET", job_key, "display_class") or
              redis.call("HGET", job_key, "class")
            local signature = redis.call("HGET", job_key, "unique_signature")
            local unique_key = ARGV[6] .. "unique:" .. (signature or "")
            redis.call("ZREM", ARGV[6] .. "index:ready:queue:" .. ARGV[1] .. ":class:" .. display_class, jid)
            redis.call("HSET", job_key, "state", "expired", "updated_at", ARGV[5])
            if signature and signature ~= "" and redis.call("GET", unique_key) == jid then
              redis.call("DEL", unique_key)
            end
            redis.call("XADD", KEYS[4], "MAXLEN", "~", "100000", "*",
              "type", "expired", "jid", jid, "queue", ARGV[1], "at", ARGV[5])
            jid = nil
          else
            break
          end
        else
          jid = nil
        end
      end
      if not jid then
        return nil
      end

      local display_class = redis.call("HGET", job_key, "display_class") or
        redis.call("HGET", job_key, "class")
      local unique_mode = redis.call("HGET", job_key, "unique_mode")
      local signature = redis.call("HGET", job_key, "unique_signature")
      local unique_key = ARGV[6] .. "unique:" .. (signature or "")
      if unique_mode == "until_executing" and signature and signature ~= "" and
         redis.call("GET", unique_key) == jid then
        redis.call("DEL", unique_key)
      end
      redis.call("ZREM", ARGV[6] .. "index:ready:queue:" .. ARGV[1] .. ":class:" .. display_class, jid)
      local ready_at = tonumber(redis.call("HGET", job_key, "ready_at") or ARGV[5])
      local queue_latency = tonumber(ARGV[5]) - ready_at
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
        "queue_latency", queue_latency,
        "reservation_number", reservation_count)
      redis.call("RPUSH", ARGV[6] .. "job_attempts:" .. jid, ARGV[3])
      redis.call("HSET", job_key,
        "state", "reserved",
        "current_attempt", ARGV[3],
        "current_token", ARGV[4],
        "process_id", ARGV[2],
        "reserved_at", ARGV[5],
        "queue_latency", queue_latency,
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
        "state", "succeeded", "finished_at", ARGV[4],
        "execution_duration", tonumber(ARGV[4]) - tonumber(redis.call("HGET", attempt_key, "reserved_at") or ARGV[4]))
      redis.call("HSET", job_key,
        "execution_duration", tonumber(ARGV[4]) - tonumber(redis.call("HGET", job_key, "reserved_at") or ARGV[4]))
      local signature = redis.call("HGET", job_key, "unique_signature")
      local unique_key = ARGV[5] .. "unique:" .. (signature or "")
      if signature and signature ~= "" and redis.call("GET", unique_key) == ARGV[1] then
        redis.call("DEL", unique_key)
      end
      redis.call("EXPIRE", job_key, ARGV[6])
      redis.call("EXPIRE", attempt_key, ARGV[6])
      redis.call("EXPIRE", ARGV[5] .. "job_attempts:" .. ARGV[1], ARGV[6])
      redis.call("XADD", KEYS[2], "MAXLEN", "~", "100000", "*",
        "type", "succeeded", "jid", ARGV[1], "attempt_id", ARGV[2], "at", ARGV[4])
      redis.call("HINCRBY", KEYS[3], "success", 1)
      redis.call("HINCRBYFLOAT", KEYS[3], "execution_seconds",
        tonumber(ARGV[4]) - tonumber(redis.call("HGET", job_key, "reserved_at") or ARGV[4]))
      redis.call("HINCRBYFLOAT", KEYS[3], "queue_latency_seconds",
        tonumber(redis.call("HGET", job_key, "queue_latency") or "0"))
      redis.call("EXPIRE", KEYS[3], ARGV[6])
      return 1
    LUA

    ACK_CANCELLED = <<~LUA
      local job_key = ARGV[5] .. "job:" .. ARGV[1]
      local attempt_key = ARGV[5] .. "attempt:" .. ARGV[2]
      if redis.call("HGET", job_key, "current_attempt") ~= ARGV[2] or
         redis.call("HGET", attempt_key, "token") ~= ARGV[3] then
        return 0
      end

      local display_class = redis.call("HGET", job_key, "display_class") or
        redis.call("HGET", job_key, "class")
      redis.call("LREM", KEYS[1], 1, ARGV[1])
      redis.call("ZREM", ARGV[5] .. "index:busy:class:" .. display_class, ARGV[1])
      redis.call("HSET", job_key,
        "state", "cancelled", "cancelled_at", ARGV[4],
        "finished_at", ARGV[4], "updated_at", ARGV[4])
      redis.call("HDEL", job_key, "current_attempt", "current_token", "process_id")
      redis.call("HSET", attempt_key,
        "state", "cancelled", "finished_at", ARGV[4],
        "execution_duration", tonumber(ARGV[4]) - tonumber(redis.call("HGET", attempt_key, "reserved_at") or ARGV[4]))
      redis.call("HSET", job_key,
        "execution_duration", tonumber(ARGV[4]) - tonumber(redis.call("HGET", job_key, "reserved_at") or ARGV[4]))
      local signature = redis.call("HGET", job_key, "unique_signature")
      local unique_key = ARGV[5] .. "unique:" .. (signature or "")
      if signature and signature ~= "" and redis.call("GET", unique_key) == ARGV[1] then
        redis.call("DEL", unique_key)
      end
      redis.call("EXPIRE", job_key, ARGV[6])
      redis.call("EXPIRE", attempt_key, ARGV[6])
      redis.call("EXPIRE", ARGV[5] .. "job_attempts:" .. ARGV[1], ARGV[6])
      redis.call("XADD", KEYS[2], "MAXLEN", "~", "100000", "*",
        "type", "cancelled", "jid", ARGV[1], "attempt_id", ARGV[2], "at", ARGV[4])
      return 1
    LUA

    CANCEL = <<~LUA
      if redis.call("EXISTS", KEYS[1]) == 0 then
        return "missing"
      end

      local state = redis.call("HGET", KEYS[1], "state")
      local queue = redis.call("HGET", KEYS[1], "queue")
      local display_class = redis.call("HGET", KEYS[1], "display_class") or
        redis.call("HGET", KEYS[1], "class")
      if state == "reserved" then
        if not redis.call("HGET", KEYS[1], "cancel_requested_at") then
          redis.call("HSET", KEYS[1], "cancel_requested_at", ARGV[2], "updated_at", ARGV[2])
          redis.call("XADD", KEYS[4], "MAXLEN", "~", "100000", "*",
            "type", "cancel_requested", "jid", ARGV[1], "queue", queue, "at", ARGV[2])
        end
        return "cancel_requested"
      end

      if state == "ready" then
        redis.call("LREM", ARGV[3] .. "queue:" .. queue, 1, ARGV[1])
        redis.call("ZREM", ARGV[3] .. "index:ready:queue:" .. queue .. ":class:" .. display_class, ARGV[1])
      elseif state == "scheduled" then
        redis.call("ZREM", KEYS[2], ARGV[1])
        redis.call("ZREM", ARGV[3] .. "index:scheduled:class:" .. display_class, ARGV[1])
      elseif state == "retry_wait" then
        redis.call("ZREM", KEYS[3], ARGV[1])
        redis.call("ZREM", ARGV[3] .. "index:retries:class:" .. display_class, ARGV[1])
      else
        return state
      end

      redis.call("HSET", KEYS[1],
        "state", "cancelled", "cancelled_at", ARGV[2], "updated_at", ARGV[2])
      local signature = redis.call("HGET", KEYS[1], "unique_signature")
      local unique_key = ARGV[3] .. "unique:" .. (signature or "")
      if signature and signature ~= "" and redis.call("GET", unique_key) == ARGV[1] then
        redis.call("DEL", unique_key)
      end
      redis.call("XADD", KEYS[4], "MAXLEN", "~", "100000", "*",
        "type", "cancelled", "jid", ARGV[1], "queue", queue, "at", ARGV[2])
      return "cancelled"
    LUA

    RETRY_DEAD = <<~LUA
      if redis.call("EXISTS", KEYS[1]) == 0 then
        return "missing"
      end
      local state = redis.call("HGET", KEYS[1], "state")
      if state ~= "dead" then
        return state
      end

      local queue = redis.call("HGET", KEYS[1], "queue")
      local display_class = redis.call("HGET", KEYS[1], "display_class") or
        redis.call("HGET", KEYS[1], "class")
      local signature = redis.call("HGET", KEYS[1], "unique_signature")
      local unique_mode = redis.call("HGET", KEYS[1], "unique_mode")
      local unique_key = ARGV[3] .. "unique:" .. (signature or "")
      local active_jid = signature and signature ~= "" and redis.call("GET", unique_key) or nil
      if active_jid and active_jid ~= ARGV[1] then
        return "duplicate"
      end
      if unique_mode ~= "none" and signature and signature ~= "" then
        local unique_ttl = tonumber(redis.call("HGET", KEYS[1], "unique_ttl") or "0")
        if unique_ttl > 0 then
          redis.call("SET", unique_key, ARGV[1], "EX", unique_ttl)
        else
          redis.call("SET", unique_key, ARGV[1])
        end
      end
      redis.call("ZREM", KEYS[2], ARGV[1])
      redis.call("ZREM", ARGV[3] .. "index:dead:class:" .. display_class, ARGV[1])
      redis.call("LPUSH", ARGV[3] .. "queue:" .. queue, ARGV[1])
      redis.call("ZADD", ARGV[3] .. "index:ready:queue:" .. queue .. ":class:" .. display_class, ARGV[2], ARGV[1])
      redis.call("HSET", KEYS[1],
        "state", "ready", "retry_count", "0", "crash_count", "0",
        "ready_at", ARGV[2], "manually_retried_at", ARGV[2], "updated_at", ARGV[2])
      redis.call("DEL", ARGV[3] .. "job_crashes:" .. ARGV[1])
      redis.call("HDEL", KEYS[1], "died_at", "error_class", "error_message", "cancel_requested_at")
      redis.call("XADD", KEYS[3], "MAXLEN", "~", "100000", "*",
        "type", "retried", "jid", ARGV[1], "queue", queue, "at", ARGV[2])
      return "retried"
    LUA

    DELETE_JOB = <<~LUA
      if redis.call("EXISTS", KEYS[1]) == 0 then
        return "missing"
      end
      local state = redis.call("HGET", KEYS[1], "state")
      if state == "reserved" then
        return "busy"
      end

      local queue = redis.call("HGET", KEYS[1], "queue")
      local display_class = redis.call("HGET", KEYS[1], "display_class") or
        redis.call("HGET", KEYS[1], "class")
      if state == "ready" then
        redis.call("LREM", ARGV[3] .. "queue:" .. queue, 1, ARGV[1])
        redis.call("ZREM", ARGV[3] .. "index:ready:queue:" .. queue .. ":class:" .. display_class, ARGV[1])
      elseif state == "scheduled" then
        redis.call("ZREM", KEYS[2], ARGV[1])
        redis.call("ZREM", ARGV[3] .. "index:scheduled:class:" .. display_class, ARGV[1])
      elseif state == "retry_wait" then
        redis.call("ZREM", KEYS[3], ARGV[1])
        redis.call("ZREM", ARGV[3] .. "index:retries:class:" .. display_class, ARGV[1])
      elseif state == "dead" then
        redis.call("ZREM", KEYS[4], ARGV[1])
        redis.call("ZREM", ARGV[3] .. "index:dead:class:" .. display_class, ARGV[1])
      end

      local signature = redis.call("HGET", KEYS[1], "unique_signature")
      local unique_key = ARGV[3] .. "unique:" .. (signature or "")
      if signature and signature ~= "" and redis.call("GET", unique_key) == ARGV[1] then
        redis.call("DEL", unique_key)
      end
      local attempts_key = ARGV[3] .. "job_attempts:" .. ARGV[1]
      local attempts = redis.call("LRANGE", attempts_key, 0, -1)
      for _, attempt_id in ipairs(attempts) do
        redis.call("DEL", ARGV[3] .. "attempt:" .. attempt_id)
      end
      redis.call("DEL", attempts_key, KEYS[1], ARGV[3] .. "job_crashes:" .. ARGV[1])
      redis.call("XADD", KEYS[5], "MAXLEN", "~", "100000", "*",
        "type", "deleted", "jid", ARGV[1], "queue", queue, "at", ARGV[2])
      return "deleted"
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
        "execution_duration", tonumber(ARGV[4]) - tonumber(redis.call("HGET", attempt_key, "reserved_at") or ARGV[4]),
        "error_class", ARGV[5], "error_message", ARGV[6],
        "backtrace", ARGV[12])
      redis.call("HSET", job_key,
        "error_class", ARGV[5], "error_message", ARGV[6],
        "backtrace", ARGV[12], "failed_at", ARGV[4],
        "execution_duration", tonumber(ARGV[4]) - tonumber(redis.call("HGET", job_key, "reserved_at") or ARGV[4]),
        "last_retry_delay", ARGV[13], "updated_at", ARGV[4])
      redis.call("HDEL", job_key, "current_attempt", "current_token", "process_id")
      redis.call("HINCRBY", KEYS[5], "failure", 1)
      redis.call("HINCRBYFLOAT", KEYS[5], "execution_seconds",
        tonumber(ARGV[4]) - tonumber(redis.call("HGET", job_key, "reserved_at") or ARGV[4]))
      redis.call("HINCRBYFLOAT", KEYS[5], "queue_latency_seconds",
        tonumber(redis.call("HGET", job_key, "queue_latency") or "0"))
      redis.call("EXPIRE", KEYS[5], ARGV[10])

      local retry_deadline = tonumber(redis.call("HGET", job_key, "retry_deadline") or "0")
      if ARGV[11] == "1" and retry_count <= max_retries and
         (retry_deadline == 0 or tonumber(ARGV[7]) <= retry_deadline) then
        redis.call("HSET", job_key, "state", "retry_wait", "retry_at", ARGV[7])
        redis.call("ZADD", KEYS[2], ARGV[7], ARGV[1])
        redis.call("ZADD", ARGV[9] .. "index:retries:class:" .. display_class, ARGV[7], ARGV[1])
        redis.call("XADD", KEYS[4], "MAXLEN", "~", "100000", "*",
          "type", "retry_wait", "jid", ARGV[1], "attempt_id", ARGV[2],
          "retry_count", retry_count, "at", ARGV[4])
        return {"retry_wait", tostring(retry_count)}
      else
        local exhausted_reason = "max_retries"
        if ARGV[11] ~= "1" then
          exhausted_reason = "non_retryable"
        elseif retry_deadline > 0 and tonumber(ARGV[7]) > retry_deadline then
          exhausted_reason = "retry_window"
        end
        redis.call("HSET", job_key, "state", "dead", "died_at", ARGV[4],
          "exhausted_reason", exhausted_reason)
        redis.call("ZADD", KEYS[3], ARGV[4], ARGV[1])
        redis.call("ZADD", ARGV[9] .. "index:dead:class:" .. display_class, ARGV[4], ARGV[1])
        local signature = redis.call("HGET", job_key, "unique_signature")
        local unique_key = ARGV[9] .. "unique:" .. (signature or "")
        if signature and signature ~= "" and redis.call("GET", unique_key) == ARGV[1] then
          redis.call("DEL", unique_key)
        end
        redis.call("EXPIRE", attempt_key, ARGV[10])
        redis.call("XADD", KEYS[4], "MAXLEN", "~", "100000", "*",
          "type", "dead", "jid", ARGV[1], "attempt_id", ARGV[2],
          "retry_count", retry_count, "at", ARGV[4])
        return {"dead", tostring(retry_count)}
      end
    LUA

    PROMOTE = <<~LUA
      if ARGV[4] ~= "" and redis.call("GET", KEYS[3]) ~= ARGV[4] then
        return -1
      end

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
              local signature = redis.call("HGET", job_key, "unique_signature")
              local unique_key = ARGV[3] .. "unique:" .. (signature or "")
              if signature and signature ~= "" and redis.call("GET", unique_key) == jid then
                redis.call("DEL", unique_key)
              end
              redis.call("XADD", KEYS[2], "MAXLEN", "~", "100000", "*",
                "type", "expired", "jid", jid, "queue", queue, "at", ARGV[1])
            else
              redis.call("LPUSH", ARGV[3] .. "queue:" .. queue, jid)
              redis.call("ZADD", ARGV[3] .. "index:ready:queue:" .. queue .. ":class:" .. display_class, ARGV[1], jid)
              local failed_at = tonumber(redis.call("HGET", job_key, "failed_at") or ARGV[1])
              redis.call("HSET", job_key, "state", "ready", "ready_at", ARGV[1],
                "retry_wait_duration", tonumber(ARGV[1]) - failed_at, "updated_at", ARGV[1])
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
      if ARGV[7] ~= "" and redis.call("GET", KEYS[5]) ~= ARGV[7] then
        return {-1, -1}
      end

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
          local crashes_key = ARGV[4] .. "job_crashes:" .. jid
          local crash_cutoff = tonumber(ARGV[5]) - tonumber(ARGV[8])
          redis.call("ZREMRANGEBYSCORE", crashes_key, "-inf", crash_cutoff)
          redis.call("ZADD", crashes_key, ARGV[5], attempt_id or (ARGV[1] .. ":" .. ARGV[5]))
          redis.call("EXPIRE", crashes_key, ARGV[8])
          local crashes = redis.call("ZCARD", crashes_key)
          redis.call("HSET", job_key, "crash_count", crashes)
          redis.call("HINCRBY", job_key, "total_crash_count", 1)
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
            local signature = redis.call("HGET", job_key, "unique_signature")
            local unique_key = ARGV[4] .. "unique:" .. (signature or "")
            if signature and signature ~= "" and redis.call("GET", unique_key) == jid then
              redis.call("DEL", unique_key)
            end
            redis.call("XADD", KEYS[4], "MAXLEN", "~", "100000", "*",
              "type", "poisoned", "jid", jid, "attempt_id", attempt_id or "",
              "process_id", ARGV[1], "at", ARGV[5])
            poisoned = poisoned + 1
          else
            redis.call("LPUSH", ARGV[4] .. "queue:" .. queue, jid)
            redis.call("ZADD", ARGV[4] .. "index:ready:queue:" .. queue .. ":class:" .. display_class, ARGV[5], jid)
            redis.call("HSET", job_key, "state", "ready", "ready_at", ARGV[5], "updated_at", ARGV[5])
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
