import http from 'k6/http';
import { check, sleep } from 'k6';
import { Trend } from 'k6/metrics';

import { apiKey, authHeaders, baseUrl, numberEnv, required } from './lib/config.js';
import { pullBody, pullUrl } from './lib/urls.js';

const BASE = baseUrl();
const KEY = apiKey();
const DEVICE_ID = required('CTT_LOAD_DEVICE_ID');
const VUS = numberEnv('CTT_LOAD_WARMUP_VUS', numberEnv('CTT_LOAD_VUS', 10));
const INTERVAL_S = numberEnv('CTT_LOAD_WARMUP_INTERVAL_S', numberEnv('CTT_LOAD_POLL_INTERVAL_S', 15));
const ROUNDS = numberEnv('CTT_LOAD_WARMUP_ROUNDS', 20);
const MEASURE_FROM = numberEnv('CTT_LOAD_WARMUP_MEASURE_FROM', 16);
const MAX_P95_MS = numberEnv('CTT_LOAD_WARMUP_MAX_P95_MS', 300);
const START_CURSOR = numberEnv('CTT_LOAD_STEADY_CURSOR', 0);

// The warmup has to look like the steady load: the same VU count, the same
// 15 s polling cadence, and the same edge path (the release points the edge at
// the new colour for this phase). The first two rounds pay the cold start; the
// last two are measured, so a colour that is still slow is not switched to.
const measure = new Trend('warmup_measure_ms', true);

export const options = {
  discardResponseBodies: false,
  scenarios: {
    warmup: {
      executor: 'per-vu-iterations',
      vus: VUS,
      iterations: ROUNDS,
      maxDuration: '6m',
      gracefulStop: '5s',
    },
  },
  thresholds: {
    checks: ['rate==1'],
    http_req_failed: ['rate==0'],
    warmup_measure_ms: [`p(95)<${MAX_P95_MS}`],
  },
  summaryTrendStats: ['avg', 'p(95)', 'max'],
};

export default function () {
  const started = Date.now();
  const response = http.post(pullUrl(BASE), pullBody({ deviceId: DEVICE_ID, cursor: START_CURSOR }), {
    headers: authHeaders(KEY),
    tags: { endpoint: 'sync-pull-warmup' },
  });

  check(response, {
    'warmup status is 200': (r) => r.status === 200,
    'warmup response carries the next cursor': (r) => {
      try {
        return typeof r.json('data.nextCursor') === 'number';
      } catch (e) {
        return false;
      }
    },
  });
  if (__ITER >= MEASURE_FROM) {
    measure.add(response.timings.duration);
  }

  const elapsed = (Date.now() - started) / 1000;
  if (__ITER + 1 < ROUNDS && elapsed < INTERVAL_S) {
    sleep(INTERVAL_S - elapsed);
  }
}
