import http from 'k6/http';
import { apiKey, authHeaders, baseUrl, numberEnv, required } from './lib/config.js';
import { isDrainComplete } from './lib/drain.js';
import {
  drainBodyBytes,
  drainComplete,
  drainDuration,
  drainPages,
  recordResponse,
} from './lib/metrics.js';
import { summarize } from './lib/summary.js';
import { slaThresholds } from './lib/thresholds.js';
import { pullBody, pullUrl } from './lib/urls.js';

const BASE = baseUrl();
const KEY = apiKey();
const DEVICE_ID = required('CTT_LOAD_DEVICE_ID');
const PAGES = numberEnv('CTT_LOAD_DRAIN_PAGES', 106);
const START_CURSOR = numberEnv('CTT_LOAD_DRAIN_START_CHANGE_ID', 0);
const MAX_DURATION = __ENV.CTT_LOAD_DRAIN_MAX_DURATION || '10m';
const MAX_MS = numberEnv('CTT_LOAD_DRAIN_MAX_MS', 120000);

export const options = {
  scenarios: {
    drain_106_pages: {
      executor: 'shared-iterations',
      vus: 1,
      iterations: 1,
      maxDuration: MAX_DURATION,
    },
  },
  thresholds: {
    ...slaThresholds(),
    drain_pages: [`count>=${PAGES}`],
    drain_duration_ms: [`p(95)<${MAX_MS}`],
    drain_complete: ['rate>0.99'],
  },
  summaryTrendStats: ['avg', 'min', 'med', 'p(90)', 'p(95)', 'max'],
};

// One iteration drains one device page by page, the way the plugin's initial
// sync does. replayFromChangeId is the plugin's own durable cursor: the server
// advanced its watermark before handing over each page, so a replay is the
// only way this run can repeat the same full history night after night.
export default function () {
  let cursor = START_CURSOR;
  let pages = 0;
  let hasMore = true;
  let stalled = false;
  const started = Date.now();
  while (pages < PAGES) {
    const previous = cursor;
    const response = http.post(
      pullUrl(BASE),
      pullBody({ deviceId: DEVICE_ID, cursor, replayFromChangeId: cursor }),
      { headers: authHeaders(KEY), tags: { endpoint: 'sync-pull' } }
    );
    recordResponse(response);
    if (response.status !== 200) {
      stalled = true;
      break;
    }
    const body = response.json('data');
    if (!body) {
      stalled = true;
      break;
    }
    // A page that does not move the cursor cannot be a page of the drain;
    // accepting it would loop over the same data and still report 106 pages.
    const next = body.nextCursor;
    if (typeof next !== 'number' || next <= previous) {
      stalled = true;
      break;
    }
    cursor = next;
    pages += 1;
    drainPages.add(1);
    drainBodyBytes.add(response.body ? response.body.length : 0);
    hasMore = body.hasMore === true;
    if (!hasMore) {
      break;
    }
  }
  // A 106-page run that still has more is not a complete drain, and a short
  // history is not the scenario the page target describes.
  drainComplete.add(isDrainComplete({ pages, expectedPages: PAGES, hasMore, stalled }));
  drainDuration.add(Date.now() - started);
}

export function handleSummary(data) {
  return summarize(data);
}
