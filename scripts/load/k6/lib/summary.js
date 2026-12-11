// Stable summary contract for the P5.1 harness.
//
// `--summary-export` changed shape between k6 releases (flat metric values in
// 2.x, nested `values` before that, and `state` only in some versions), so the
// harness writes its own file from handleSummary instead of parsing k6's.
// run.sh reads only this schema.
//
// A required metric that k6 did not emit is listed in `missing_metrics` and
// left out of the summary. The runner treats that as a red run: a zero is a
// measurement, an absent metric is not.

function numberOr(value) {
  return typeof value === 'number' && Number.isFinite(value) ? value : undefined;
}

function trendStat(metrics, name, stat) {
  const metric = metrics[name];
  if (!metric) {
    return undefined;
  }
  if (metric.values && typeof metric.values[stat] === 'number') {
    return metric.values[stat];
  }
  return numberOr(metric[stat]);
}

function counterValue(metrics, name) {
  const metric = metrics[name];
  if (!metric) {
    return undefined;
  }
  if (metric.values && typeof metric.values.count === 'number') {
    return metric.values.count;
  }
  return numberOr(metric.count);
}

function rateValue(metrics, name) {
  const metric = metrics[name];
  if (!metric) {
    return undefined;
  }
  if (metric.values && typeof metric.values.rate === 'number') {
    return metric.values.rate;
  }
  return numberOr(metric.value);
}

export function summarize(data) {
  const metrics = data.metrics || {};
  const state = data.state || {};
  const missing = [];
  const required = (value, name) => {
    if (value === undefined) {
      missing.push(name);
    }
    return value;
  };

  const scenario = __ENV.CTT_LOAD_SCENARIO_NAME || 'load';
  const summary = {
    scenario,
    p95_ms: required(trendStat(metrics, 'http_req_duration', 'p(95)'), 'http_req_duration'),
    duration_ms: required(numberOr(state.testRunDurationMs), 'testRunDurationMs'),
    requests: required(counterValue(metrics, 'http_reqs'), 'http_reqs'),
    data_received_bytes: required(counterValue(metrics, 'data_received'), 'data_received'),
    server_error_rate: required(rateValue(metrics, 'server_errors'), 'server_errors'),
    rate_limited_rate: required(rateValue(metrics, 'rate_limited'), 'rate_limited'),
    client_error_rate: required(rateValue(metrics, 'client_errors'), 'client_errors'),
  };
  if (scenario === 'drain') {
    summary.drain_pages = required(counterValue(metrics, 'drain_pages'), 'drain_pages');
    summary.drain_payload_bytes = required(
      counterValue(metrics, 'drain_body_bytes'),
      'drain_body_bytes'
    );
    summary.drain_duration_ms = required(
      trendStat(metrics, 'drain_duration_ms', 'p(95)'),
      'drain_duration_ms'
    );
    summary.drain_complete = required(rateValue(metrics, 'drain_complete'), 'drain_complete');
  }
  if (scenario === 'leaderboard') {
    // k6 does not emit this counter when nothing was dropped, so absence means
    // zero here, unlike the required signals above. The runner's expected
    // sample count still gates the run.
    const dropped = counterValue(metrics, 'dropped_iterations');
    if (dropped !== undefined) {
      summary.dropped_iterations = dropped;
    }
  }
  summary.missing_metrics = missing;

  const json = `${JSON.stringify(summary, null, 2)}\n`;
  const path = __ENV.CTT_LOAD_SUMMARY_PATH;
  if (path) {
    return { [path]: json };
  }
  return { stdout: json };
}
