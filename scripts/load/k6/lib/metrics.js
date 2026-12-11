import { Counter, Rate, Trend } from 'k6/metrics';

export const serverErrors = new Rate('server_errors');
export const rateLimited = new Rate('rate_limited');
export const clientErrors = new Rate('client_errors');
export const drainPages = new Counter('drain_pages');
export const drainBodyBytes = new Counter('drain_body_bytes');
export const drainDuration = new Trend('drain_duration_ms', true);
export const drainComplete = new Rate('drain_complete');

// Statuses are split three ways so a threshold can tell a broken server
// (5xx or transport failure), a bucket that the harness overran (429), and a
// credential or device mistake (other 4xx) apart.
export function recordResponse(response) {
  serverErrors.add(response.status === 0 || response.status >= 500);
  rateLimited.add(response.status === 429);
  clientErrors.add(response.status >= 400 && response.status < 500 && response.status !== 429);
}
