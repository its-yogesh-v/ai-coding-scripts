# Self-learning token usage estimation engine for Claude Code status line.
# Pure jq (compatible with jq 1.6+). Local only; stores no prompts, responses, or code.

def default_config:
  {
    retention_days: 90,
    max_observations: 2000,
    max_seen_ids_per_session: 500,
    max_sessions_in_state: 50,
    min_delta_pct_whole: 2.0,
    min_delta_pct_fractional: 0.5,
    min_observations_for_estimate: 3,
    min_pct_coverage_five_hour: 5.0,
    min_pct_coverage_seven_day: 4.0,
    half_life_days_five_hour: 5.0,
    half_life_days_seven_day: 14.0,
    external_low_ratio: 0.15,
    outlier_high_ratio: 6.0,
    dominant_share_threshold: 0.80,
    show_confidence: false,
    weights: {
      input: 1.0,
      output: 5.0,
      cache_creation: 1.25,
      cache_read: 0.1
    }
  };

def merge_config($user):
  if ($user | type) == "object" then
    default_config as $d |
    ($d + ($user | del(.weights))) + {
      weights: ($d.weights + (if ($user.weights | type) == "object" then $user.weights else {} end))
    }
  else
    default_config
  end;

def num_or_zero:
  if . == null then 0
  else (try tonumber catch 0) | if . < 0 then 0 elif isnan or isinfinite then 0 else . end
  end;

def clamp_pct:
  if . == null then null
  else
    (try tonumber catch null) |
    if . == null or isnan or isinfinite then null
    elif . < 0 then 0
    elif . > 100 then 100
    else . end
  end;

def round1: (. * 10 | round) / 10;
def round2: (. * 100 | round) / 100;

def fmt_pct:
  if . == null then ""
  else
    round1 |
    if . == floor then floor | tostring else tostring end
  end;

def fmt_tokens:
  num_or_zero as $n |
  if $n >= 999950000 then
    (($n / 1000000000) | round1 | if . == floor then floor | tostring else tostring end) + "B"
  elif $n >= 999950 then
    (($n / 1000000) | round1 | if . == floor then floor | tostring else tostring end) + "M"
  elif $n >= 1000 then
    (($n / 1000) | round1 | if . == floor then floor | tostring else tostring end) + "K"
  else
    ($n | round | tostring)
  end;

# Round estimated token counts to ~2 significant digits to avoid implying false precision.
def round_sig2:
  if . <= 0 then 0
  else
    (log10 | floor) as $exp |
    (pow(10; $exp - 1)) as $scale |
    ((. / $scale) | round) * $scale
  end;

def fmt_tokens_sig2:
  num_or_zero | round_sig2 |
  if . >= 1000000000 then
    ((. / 1000000000) | round1 | if . == floor then floor | tostring else tostring end) + "B"
  elif . >= 1000000 then
    ((. / 1000000) | round1 | if . == floor then floor | tostring else tostring end) + "M"
  elif . >= 1000 then
    ((. / 1000) | round | tostring) + "K"
  else
    (round | tostring)
  end;

def normalize_model($id; $display):
  ((($id // $display // "unknown") | tostring) | ascii_downcase) as $raw |
  if ($raw | contains("opus")) then "opus"
  elif ($raw | contains("sonnet")) then "sonnet"
  elif ($raw | contains("haiku")) then "haiku"
  elif $raw == "" or $raw == "?" then "unknown"
  else $raw | sub("^claude-"; "") | sub("-[0-9]{8}$"; "")
  end;

def normalize_effort($e):
  if $e == null then "unknown"
  else ($e | tostring | ascii_downcase) | if . == "" then "unknown" else . end
  end;

def tok_zero:
  {input: 0, output: 0, cache_creation: 0, cache_read: 0};

def tok_add($a; $b):
  {
    input: (($a.input | num_or_zero) + ($b.input | num_or_zero)),
    output: (($a.output | num_or_zero) + ($b.output | num_or_zero)),
    cache_creation: (($a.cache_creation | num_or_zero) + ($b.cache_creation | num_or_zero)),
    cache_read: (($a.cache_read | num_or_zero) + ($b.cache_read | num_or_zero))
  };

def tok_total:
  (.input | num_or_zero) + (.output | num_or_zero) +
  (.cache_creation | num_or_zero) + (.cache_read | num_or_zero);

def tok_weighted($w):
  (.input | num_or_zero) * ($w.input // 1.0) +
  (.output | num_or_zero) * ($w.output // 5.0) +
  (.cache_creation | num_or_zero) * ($w.cache_creation // 1.25) +
  (.cache_read | num_or_zero) * ($w.cache_read // 0.1);

def dominant_key($map; $threshold):
  if ($map | type) != "object" or ($map | length) == 0 then "unknown"
  else
    ($map | to_entries | map({key, value: (.value | num_or_zero)})) as $entries |
    ($entries | map(.value) | add // 0) as $sum |
    if $sum <= 0 then "unknown"
    else
      ($entries | max_by(.value)) as $top |
      if ($top.value / $sum) >= $threshold then $top.key else "mixed" end
    end
  end;

def add_to_map($map; $key; $val):
  if ($val | num_or_zero) <= 0 then ($map // {})
  else ($map // {}) | .[$key] = ((.[$key] | num_or_zero) + ($val | num_or_zero))
  end;

def is_fractional_pct($p):
  ($p != null) and (($p | floor) != $p);

def median:
  if length == 0 then 0
  else
    sort as $s |
    (length / 2 | floor) as $m |
    if (length % 2) == 1 then $s[$m]
    else ($s[$m - 1] + $s[$m]) / 2
    end
  end;

def empty_accumulator($pct; $resets_at; $now):
  {
    resets_at: $resets_at,
    start_pct: $pct,
    last_pct: $pct,
    start_ts: $now,
    last_ts: $now,
    fractional_seen: is_fractional_pct($pct),
    tokens: tok_zero,
    cost_usd: 0,
    model_tokens: {},
    effort_tokens: {}
  };

def empty_state:
  {
    version: 1,
    account_totals: (tok_zero + {cost_usd: 0}),
    recent_mix: tok_zero,
    windows: {},
    sessions: {},
    transcript_offsets: {},
    seen_ids: {}
  };

def normalize_state:
  if type != "object" then empty_state
  else
    empty_state + . |
    .account_totals = (tok_zero + {cost_usd: 0} + (if (.account_totals | type) == "object" then .account_totals else {} end)) |
    .recent_mix = (tok_zero + (if (.recent_mix | type) == "object" then .recent_mix else {} end)) |
    .windows = (if (.windows | type) == "object" then .windows else {} end) |
    .sessions = (if (.sessions | type) == "object" then .sessions else {} end) |
    .transcript_offsets = (if (.transcript_offsets | type) == "object" then .transcript_offsets else {} end) |
    .seen_ids = (if (.seen_ids | type) == "object" then .seen_ids else {} end)
  end;

# Compute pooled weighted fit for a subset of observations.
def fit_pool($obs; $window; $cfg; $now; $min_obs; $min_cov; $fallback_level):
  (if $window == "five_hour" then ($cfg.half_life_days_five_hour // 5.0)
   else ($cfg.half_life_days_seven_day // 14.0) end) as $hl |
  ($cfg.weights // default_config.weights) as $weights |
  ($obs | map(select(.window == $window))) as $all_w |
  ($all_w | map(select((.suspicious // null) == null and (.delta_pct | num_or_zero) > 0 and (.tokens | tok_total) > 0))) as $clean |
  ($all_w | length) as $total_n |
  ($clean | length) as $clean_n |
  ($all_w | map(select((.suspicious // null) != null)) | length) as $susp_n |
  (if $total_n > 0 then ($susp_n / $total_n) else 0 end) as $susp_ratio |
  ($clean | map(.delta_pct | num_or_zero) | add // 0) as $coverage |
  if $clean_n == 0 then
    {
      confidence: "Learning",
      obs_count: 0,
      total_obs: $total_n,
      coverage_pct: 0,
      suspicious_ratio: ($susp_ratio | round2),
      raw_tokens_per_pct: null,
      weighted_tokens_per_pct: null,
      rel_error: null,
      fallback_level: $fallback_level
    }
  else
    # Attach recency weight and per-observation rates.
    ($clean | map(
      (($now - (.end_ts // $now)) / 86400 | if . < 0 then 0 else . end) as $age_d |
      (pow(0.5; $age_d / (if $hl <= 0 then 14 else $hl end))) as $w |
      (.tokens | tok_total) as $raw |
      (.tokens | tok_weighted($weights)) as $wt |
      (.delta_pct | num_or_zero) as $dp |
      {
        w: $w,
        dp: $dp,
        raw: $raw,
        wt: $wt,
        raw_rate: ($raw / $dp),
        wt_rate: ($wt / $dp)
      }
    )) as $pts |
    # Robust outlier trimming using median rate when we have enough samples.
    ($pts | map(.wt_rate) | median) as $med_wt |
    (if $clean_n >= 5 and $med_wt > 0 then
       $pts | map(select(.wt_rate >= ($med_wt * 0.25) and .wt_rate <= ($med_wt * 4.0)))
     else
       $pts
     end) as $trimmed |
    (if ($trimmed | length) >= 2 then $trimmed else $pts end) as $fit_pts |
    ($fit_pts | map(.w * .dp) | add // 0) as $sum_wdp |
    ($fit_pts | map(.w * .raw) | add // 0) as $sum_wraw |
    ($fit_pts | map(.w * .wt) | add // 0) as $sum_wwt |
    (if $sum_wdp > 0 then ($sum_wraw / $sum_wdp) else null end) as $raw_per_pct |
    (if $sum_wdp > 0 then ($sum_wwt / $sum_wdp) else null end) as $wt_per_pct |
    # Relative prediction error (median absolute percentage error against pooled fit).
    (if $wt_per_pct != null and $wt_per_pct > 0 then
       $fit_pts | map(((.wt_rate - $wt_per_pct) | fabs) / $wt_per_pct) | median
     else null end) as $rel_err |
    # Confidence level.
    (if $clean_n < $min_obs or $coverage < $min_cov or $wt_per_pct == null or $wt_per_pct <= 0 then
       "Learning"
     elif $susp_ratio > 0.30 or ($rel_err != null and $rel_err > 0.50) then
       "Low"
     elif $clean_n >= 10 and $coverage >= 25.0 and ($rel_err // 1) <= 0.25 and $susp_ratio <= 0.10 and $fallback_level == 0 then
       "High"
     elif $clean_n >= 5 and $coverage >= 10.0 and ($rel_err // 1) <= 0.50 and $susp_ratio <= 0.20 and $fallback_level <= 1 then
       "Medium"
     else
       "Low"
     end) as $conf |
    {
      confidence: $conf,
      obs_count: $clean_n,
      total_obs: $total_n,
      coverage_pct: ($coverage | round1),
      suspicious_ratio: ($susp_ratio | round2),
      raw_tokens_per_pct: (if $raw_per_pct == null then null else ($raw_per_pct | round) end),
      weighted_tokens_per_pct: (if $wt_per_pct == null then null else ($wt_per_pct | round) end),
      rel_error: (if $rel_err == null then null else ($rel_err | round2) end),
      fallback_level: $fallback_level
    }
  end;

# Build estimates.json from observations array.
def fit_all_estimates($obs; $cfg; $now):
  ($cfg.min_observations_for_estimate // 3) as $min_obs |
  ($cfg.retention_days // 90) as $ret_days |
  ($now - ($ret_days * 86400)) as $cutoff |
  ($obs | map(select((.end_ts // 0) >= $cutoff))) as $recent_obs |
  reduce ["five_hour", "seven_day"][] as $win (
    {version: 1, updated_at: $now, windows: {}};
    (if $win == "five_hour" then ($cfg.min_pct_coverage_five_hour // 5.0)
     else ($cfg.min_pct_coverage_seven_day // 4.0) end) as $min_cov |
    ($recent_obs | map(select(.window == $win))) as $wobs |
    (fit_pool($wobs; $win; $cfg; $now; $min_obs; $min_cov; 2)) as $global_fit |
    ($wobs | map(.model // "unknown") | map(select(. != "unknown" and . != "mixed")) | unique) as $models |
    (reduce $models[] as $m (
      {};
      .[$m] = fit_pool($wobs | map(select(.model == $m)); $win; $cfg; $now; $min_obs; $min_cov; 1)
    )) as $by_model |
    ($wobs | map(select((.model // "unknown") != "unknown" and .model != "mixed" and (.effort // "unknown") != "unknown" and .effort != "mixed")) |
      map("\(.model)|\(.effort)") | unique) as $pairs |
    (reduce $pairs[] as $me (
      {};
      ($me | split("|")) as $parts |
      .[$me] = fit_pool($wobs | map(select(.model == $parts[0] and .effort == $parts[1])); $win; $cfg; $now; $min_obs; $min_cov; 0)
    )) as $by_model_effort |
    .windows[$win] = {
      global: $global_fit,
      by_model: $by_model,
      by_model_effort: $by_model_effort
    }
  );

def lookup_estimate($estimates; $window; $model; $effort):
  ($estimates.windows[$window] // {}) as $w |
  ($w.by_model_effort["\($model)|\($effort)"] // null) as $me |
  ($w.by_model[$model] // null) as $mo |
  ($w.global // null) as $gl |
  if ($me != null and $me.confidence != "Learning") then $me
  elif ($mo != null and $mo.confidence != "Learning") then $mo
  elif ($gl != null and $gl.confidence != "Learning") then $gl
  elif $me != null then $me
  elif $mo != null then $mo
  elif $gl != null then $gl
  else {confidence: "Learning", obs_count: 0, raw_tokens_per_pct: null, weighted_tokens_per_pct: null, fallback_level: 2}
  end;

def estimate_remaining($est; $used_pct; $recent_mix; $cfg):
  ($cfg.weights // default_config.weights) as $weights |
  if $used_pct == null then
    {status: "na", text: "", confidence: "Learning", tokens_left: null}
  elif $used_pct >= 100 then
    {status: "exhausted", text: "0 tokens left", confidence: ($est.confidence // "High"), tokens_left: 0}
  elif ($est.confidence // "Learning") == "Learning" or ($est.weighted_tokens_per_pct == null and $est.raw_tokens_per_pct == null) then
    {status: "learning", text: "Learning…", confidence: "Learning", tokens_left: null}
  else
    (100 - $used_pct) as $left_pct |
    ($recent_mix | tok_total) as $mix_raw |
    ($recent_mix | tok_weighted($weights)) as $mix_wt |
    (if $mix_raw > 0 and $mix_wt > 0 and ($est.weighted_tokens_per_pct // 0) > 0 then
       # Convert remaining weighted budget to raw tokens at the recent workload mix.
       ($est.weighted_tokens_per_pct * $left_pct) / ($mix_wt / $mix_raw)
     elif ($est.raw_tokens_per_pct // 0) > 0 then
       $est.raw_tokens_per_pct * $left_pct
     else
       null
     end) as $tokens_left |
    if $tokens_left == null or $tokens_left < 0 then
      {status: "learning", text: "Learning…", confidence: "Learning", tokens_left: null}
    else
      ($tokens_left | fmt_tokens_sig2) as $fmt |
      ($est.confidence // "Low") as $conf |
      {
        status: "ok",
        text: (if ($cfg.show_confidence // false) then "~\($fmt) tokens left (\($conf | ascii_downcase))" else "~\($fmt) tokens left" end),
        confidence: $conf,
        tokens_left: ($tokens_left | round_sig2)
      }
    end
  end;

# Estimate how much quota percentage a token delta represents (used by task tracker).
def estimate_task_pct($est; $tok; $cfg):
  ($cfg.weights // default_config.weights) as $weights |
  if ($est.confidence // "Learning") == "Learning" then null
  elif ($est.weighted_tokens_per_pct // 0) > 0 then
    (($tok | tok_weighted($weights)) / $est.weighted_tokens_per_pct) | round2
  elif ($est.raw_tokens_per_pct // 0) > 0 then
    (($tok | tok_total) / $est.raw_tokens_per_pct) | round2
  else null
  end;
