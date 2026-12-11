import { trimBase } from './urls.js';

const DEFAULT_BASE_URL = 'http://127.0.0.1:18080/ctt-server';

export function required(name) {
  const value = __ENV[name];
  if (typeof value !== 'string' || value.trim().length === 0) {
    throw new Error(`${name} is required`);
  }
  return value.trim();
}

export function numberEnv(name, fallback) {
  const raw = __ENV[name];
  if (raw === undefined || raw === null || raw === '') {
    return fallback;
  }
  const value = Number(raw);
  if (!Number.isFinite(value)) {
    throw new Error(`${name} must be a number`);
  }
  return value;
}

export function baseUrl() {
  return trimBase(__ENV.CTT_LOAD_BASE_URL || DEFAULT_BASE_URL);
}

export function apiKey() {
  return required('CTT_LOAD_API_KEY');
}

export function apiKeys() {
  const raw = __ENV.CTT_LOAD_API_KEYS;
  if (typeof raw === 'string' && raw.trim().length > 0) {
    const keys = raw
      .split(/[\s,;]+/)
      .map((key) => key.trim())
      .filter((key) => key.length > 0);
    if (keys.length > 0) {
      return keys;
    }
  }
  return [apiKey()];
}

export function authHeaders(key) {
  return {
    Authorization: `Bearer ${key}`,
    Accept: 'application/json',
    'Content-Type': 'application/json',
  };
}
