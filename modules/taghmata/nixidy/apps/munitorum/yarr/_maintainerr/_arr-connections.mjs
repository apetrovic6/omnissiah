// Keeps Maintainerr's Radarr and Sonarr connections on the in-cluster address
// and the current API key, through its own settings API on localhost.
// Runs once per pod start (./default.nix); exits non-zero to be run again.
//
// An entry counts as ours when its address is one of the names of that very
// app (`hosts`). All of ours are updated in place: rules refer to the entry's
// id. An entry with any other address may be a different server, and pointing
// it here would make its rules delete from the wrong library, so it is left
// alone and ours is added next to it. Nothing is ever deleted.
//
// Never log a response body or a caught request: both can hold keys.
import { readFileSync } from 'node:fs';
import { setTimeout as sleep } from 'node:timers/promises';

const { API_URL, KEYS_DIR, DOMAIN } = process.env;
const WAIT_MS = Number(process.env.WAIT_MS ?? 300_000);
const log = (message) => console.log(`arr-connections: ${message}`);

const apps = ['radarr', 'sonarr'].map((name) => ({
  name,
  title: name[0].toUpperCase() + name.slice(1),
  url: `http://${name}.yarr.svc.cluster.local`,
  hosts: [
    name,
    `${name}.yarr`,
    `${name}.yarr.svc`,
    `${name}.yarr.svc.cluster.local`,
    `${name}.${DOMAIN}`,
  ],
}));

async function request(method, path, body) {
  let response;
  try {
    response = await fetch(`${API_URL}${path}`, {
      method,
      headers: body && { 'content-type': 'application/json' },
      body: body && JSON.stringify(body),
      signal: AbortSignal.timeout(15_000),
    });
  } catch (error) {
    throw new Error(`${method} ${path}: ${error.cause?.code ?? error.name}`);
  }
  if (!response.ok) throw new Error(`${method} ${path}: HTTP ${response.status}`);
  try {
    return await response.json();
  } catch {
    // The parser's own message quotes the body.
    throw new Error(`${method} ${path}: the answer is not JSON`);
  }
}

async function waitUntilReady() {
  const deadline = Date.now() + WAIT_MS;
  for (;;) {
    try {
      return await request('GET', '/api/health/ready');
    } catch (error) {
      if (Date.now() > deadline) throw new Error(`Maintainerr is not ready (${error.message})`);
      await sleep(2_000);
    }
  }
}

function readKey({ name }) {
  const file = `${name.toUpperCase()}_API_KEY`;
  let key = '';
  try {
    key = readFileSync(`${KEYS_DIR}/${file}`, 'utf8').trim();
  } catch {}
  if (!key) throw new Error(`no ${file} in the arr-api-keys Secret`);
  return key;
}

function isOurs({ hosts }, entry) {
  let url;
  try {
    url = new URL(entry.url);
  } catch {
    return false;
  }
  return (
    url.port === '' &&
    /^\/*$/.test(url.pathname) &&
    hosts.includes(url.hostname.replace(/\.$/, ''))
  );
}

// A refused save still answers 2xx, with code 0.
async function save(method, path, body) {
  const result = await request(method, path, body);
  if (result?.code !== 1) throw new Error(`${method} ${path}: Maintainerr did not save it`);
}

async function sync(app) {
  const apiKey = readKey(app);
  const path = `/api/settings/${app.name}`;
  const entries = await request('GET', path);
  if (!Array.isArray(entries)) throw new Error(`GET ${path}: not a list`);

  const ours = entries.filter((entry) => isOurs(app, entry));
  const others = entries.length - ours.length;
  if (others > 0) log(`${app.name}: left ${others} entry(s) with another address alone`);

  if (ours.length === 0) {
    await save('POST', path, { serverName: app.title, url: app.url, apiKey });
    log(`${app.name}: added`);
  }
  for (const { id, serverName, url, apiKey: storedKey } of ours) {
    if (url === app.url && storedKey === apiKey) {
      log(`${app.name}: entry ${id} is up to date`);
      continue;
    }
    // PUT keeps the fields left out here (the exclusion tag settings).
    await save('PUT', `${path}/${id}`, { serverName, url: app.url, apiKey });
    log(`${app.name}: entry ${id} updated`);
  }
}

let failed = false;
try {
  await waitUntilReady();
  for (const app of apps) {
    try {
      await sync(app);
    } catch (error) {
      failed = true;
      log(`ERROR ${app.name}: ${error.message}`);
    }
  }
} catch (error) {
  failed = true;
  log(`ERROR ${error.message}`);
}
process.exitCode = failed ? 1 : 0;
