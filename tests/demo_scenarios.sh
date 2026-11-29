#!/usr/bin/env bash
# 演示两个已修复场景的 API 请求（对运行中的服务发真实 HTTP 请求）。
#
# 前置：服务已启动，例如
#   docker compose up --build -d
# 用法：
#   bash tests/demo_scenarios.sh            # 默认打 http://127.0.0.1:8000
#   BASE=http://host:port bash tests/demo_scenarios.sh
#
# 场景 1（专家暂停）：暂停立即生效、不等待在跑批次；暂停期间不启动新批次、
#   已取去凑批的样本仍占等候名额；在跑批次照常出分；恢复后积压样本继续组批。
# 场景 2（等候名额/报忙）：任一目标专家等候队列已满即 503 报忙、两边都不入队；
#   暂停期间未开跑的样本也算名额，不会超额接单。
set -euo pipefail

BASE="${BASE:-http://127.0.0.1:8000}"
# 以下两个值需与服务实际运行参数一致（默认与 docker-compose.yml 相同）
QUEUE_MAX="${QUEUE_MAX:-32}"
INFERENCE_DELAY_MS="${INFERENCE_DELAY_MS:-50}"

# 门控权重固定，这三条向量的路由确定（已用 app.models.ExpertPool 验证）：
V01='[-0.40375,0.54826,-0.130483,-1.374426,-0.477279,0.656622,-0.232283,-0.148733,0.641837,1.82461,-0.713189,1.348207,-1.230013,0.174978,-1.16953,1.351458]'  # -> 专家 {0,1}
V12='[2.559458,3.150908,1.618413,0.827107,-0.663822,0.994486,-0.442692,-0.021651,-0.290433,0.28383,1.288078,-0.555584,-0.985404,-1.002957,-0.968277,-1.431103]'   # -> 专家 {1,2}

CODE=""
BODY=""
req() { # req METHOD PATH [JSON]
  local args=(-sS -w $'\n%{http_code}' -X "$1" "$BASE$2")
  if [[ $# -ge 3 ]]; then
    args+=(-H 'Content-Type: application/json' -d "$3")
  fi
  BODY=$(curl "${args[@]}")
  CODE=${BODY##*$'\n'}
  BODY=${BODY%$'\n'*}
}

submit() { req POST /samples "{\"vector\": $1}"; }

pause() { # pause EXPERT_ID true|false
  req POST "/experts/$1/pause" "{\"paused\": $2}"
  [[ "$CODE" == 200 ]] || { echo "暂停/恢复专家 $1 失败: HTTP $CODE $BODY" >&2; exit 1; }
}

expert() { # expert ID -> 该专家的状态行（JSON）
  req GET /experts
  echo "$BODY" | jq -c ".[] | select(.expert_id == $1)"
}

wait_completed() { # wait_completed SAMPLE_ID
  local deadline=$((SECONDS + 15)) st
  while (( SECONDS < deadline )); do
    req GET "/samples/$1"
    st=$(echo "$BODY" | jq -r .status)
    [[ "$st" == "completed" ]] && return 0
    sleep 0.1
  done
  echo "样本 $1 未在超时内完成（最后状态 $st）" >&2; exit 1
}

assert() { # assert 描述 实际值 期望值
  if [[ "$2" != "$3" ]]; then
    echo "断言失败: $1 —— 实际 [$2]，期望 [$3]" >&2; exit 1
  fi
  echo "  ✓ $1: $2"
}

echo "-- 0) 预检：恢复全部专家并等待队列排空（保证可重复执行）"
pause 0 false; pause 1 false; pause 2 false
DEADLINE=$((SECONDS + 20))
while (( SECONDS < DEADLINE )); do
  req GET /experts
  [[ "$(echo "$BODY" | jq '[.[] | .queue_depth] | add')" == "0" ]] && break
  sleep 0.2
done
req GET /experts
assert "全部队列排空" "$(echo "$BODY" | jq '[.[] | .queue_depth] | add')" "0"

echo "== 场景 1：专家暂停（立即生效 / 不开新批 / 在跑批次照常出分 / 恢复后继续）=="

echo "-- 1) 暂停专家 0"
pause 0 true
assert "专家0 paused" "$(expert 0 | jq -r .paused)" "true"
E0_BATCHES_BEFORE=$(expert 0 | jq -r .total_batches)

echo "-- 2) 提交路由到 {0,1} 的样本：专家 1 照常出分，专家 0 暂停不出分"
submit "$V01"; assert "受理" "$CODE" "202"
SID_A=$(echo "$BODY" | jq -r .sample_id)
assert "路由到 {0,1}" "$(echo "$BODY" | jq -c '[.selected_experts[].expert_id] | sort')" "[0,1]"
sleep 0.3   # 超过凑批 20ms + 推理 50ms
req GET "/samples/$SID_A"
assert "样本状态（专家0暂停中）" "$(echo "$BODY" | jq -r .status)" "processing"
assert "专家1已出分" "$(echo "$BODY" | jq -r '.expert_scores[] | select(.expert_id==1) | .done')" "true"
assert "专家0未出分" "$(echo "$BODY" | jq -r '.expert_scores[] | select(.expert_id==0) | .done')" "false"
E0=$(expert 0)
assert "专家0暂停期间未启动新批次" "$(echo "$E0" | jq -r .total_batches)" "$E0_BATCHES_BEFORE"
assert "专家0等候名额仍被该样本占用" "$(echo "$E0" | jq -r .queue_depth)" "1"

echo "-- 3) 不经过专家 0 的样本照常完成（其他专家继续推理）"
submit "$V12"; SID_B=$(echo "$BODY" | jq -r .sample_id)
wait_completed "$SID_B"
req GET "/samples/$SID_B"
assert "样本状态" "$(echo "$BODY" | jq -r .status)" "completed"

echo "-- 4) 批次在跑时暂停专家 1：响应不等待在跑批次出分，在跑批次照常出分"
submit "$V12"
SUBMIT_BODY="$BODY"   # 先存下响应，jq 解析（约 80ms）放到关键路径之外
# 等批次开跑（凑批 20ms 后开跑，推理 50ms），让暂停落在批次运行窗口内；
# 若机器较慢导致下面的 running_batch 断言偶发失败，可加大服务的 INFERENCE_DELAY_MS 拉宽窗口
sleep 0.03
START_MS=$(date +%s%3N)
req POST /experts/1/pause '{"paused": true}'
ELAPSED=$(( $(date +%s%3N) - START_MS ))
[[ "$CODE" == 200 ]] || { echo "暂停专家 1 失败: HTTP $CODE $BODY" >&2; exit 1; }
PAUSE_BODY="$BODY"   # 暂停接口返回的是暂停生效那一刻的专家状态
SID_C=$(echo "$SUBMIT_BODY" | jq -r .sample_id)
echo "  ✓ 暂停响应耗时 ${ELAPSED}ms（推理耗时 ${INFERENCE_DELAY_MS}ms，未等待在跑批次）"
[[ "$ELAPSED" -lt "$INFERENCE_DELAY_MS" ]] || { echo "暂停响应过慢，疑似等待了在跑批次" >&2; exit 1; }
assert "暂停确认时专家1已暂停" "$(echo "$PAUSE_BODY" | jq -r .paused)" "true"
assert "暂停确认时在跑批次未被取消" "$(echo "$PAUSE_BODY" | jq -r .running_batch)" "true"
wait_completed "$SID_C"   # 已开跑的批次照常出分
echo "  ✓ 在跑批次照常出分: $SID_C completed"
pause 1 false

echo "-- 5) 恢复专家 0：积压样本继续组批出分"
pause 0 false
wait_completed "$SID_A"
req GET "/samples/$SID_A"
echo "  ✓ 恢复后出分: final_score=$(echo "$BODY" | jq -r .final_score) reinspect=$(echo "$BODY" | jq -r .reinspect)"

echo
echo "== 场景 2：等候名额与报忙（未开跑样本占名额 / 满了报忙 / 两边都不入队）=="

echo "-- 1) 暂停全部专家，样本只进不出"
pause 0 true; pause 1 true; pause 2 true

echo "-- 2) 同一路由 {0,1} 的向量连提 ${QUEUE_MAX} 次，全部受理"
submit "$V01"; FIRST_SID=$(echo "$BODY" | jq -r .sample_id)
sleep 0.1   # 让消费者把第 1 条取出凑批（暂停中不会开跑，但名额必须仍被占用）
echo "  第 1 条已被取出凑批，专家0名额占用: $(expert 0 | jq -c '{queue_depth, queue_max}')"
for i in $(seq 2 "$QUEUE_MAX"); do
  submit "$V01"
  [[ "$CODE" == 202 ]] || { echo "第 $i 条未受理: HTTP $CODE $BODY" >&2; exit 1; }
done
echo "  ✓ ${QUEUE_MAX} 条全部 202 受理"

echo "-- 3) 第 $((QUEUE_MAX + 1)) 条：目标专家等候队列已满，报忙且两边都不入队"
submit "$V01"
assert "HTTP 状态码" "$CODE" "503"
assert "busy_experts" "$(echo "$BODY" | jq -c '.detail.busy_experts | sort')" "[0,1]"
echo "  响应: $(echo "$BODY" | jq -c .detail)"

echo "-- 4) 拒收样本不留痕：目标专家名额正好占满，无关专家为 0"
assert "专家0 queue_depth" "$(expert 0 | jq -r .queue_depth)" "$QUEUE_MAX"
assert "专家1 queue_depth" "$(expert 1 | jq -r .queue_depth)" "$QUEUE_MAX"
assert "专家2 queue_depth" "$(expert 2 | jq -r .queue_depth)" "0"

echo "-- 5) 恢复全部专家：积压样本排空"
pause 0 false; pause 1 false; pause 2 false
DEADLINE=$((SECONDS + 20))
while (( SECONDS < DEADLINE )); do
  req GET /experts
  [[ "$(echo "$BODY" | jq '[.[] | .queue_depth] | add')" == "0" ]] && break
  sleep 0.2
done
req GET /experts
assert "全部队列排空" "$(echo "$BODY" | jq '[.[] | .queue_depth] | add')" "0"
wait_completed "$FIRST_SID"
echo "$BODY" >/dev/null
req GET /experts
echo "  最终专家状态:"
echo "$BODY" | jq -c '.[] | {expert_id, paused, queue_depth, total_batches, total_samples}'

echo
echo "两个场景演示完毕，全部断言通过。"
