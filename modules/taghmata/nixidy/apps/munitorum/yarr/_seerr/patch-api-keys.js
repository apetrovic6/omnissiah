const fs = require('node:fs');
const { dirname, join } = require('node:path');

function patch(path) {
  let input;
  try {
    input = fs.openSync(path, 'r');
  } catch (error) {
    if (error.code === 'ENOENT') return; // Seerr creates the settings on first boot.
    throw error;
  }
  let metadata, settings;
  try {
    metadata = fs.fstatSync(input);
    settings = JSON.parse(fs.readFileSync(input, 'utf8'));
  } finally {
    fs.closeSync(input);
  }
  if (!settings || typeof settings !== 'object' || Array.isArray(settings)) {
    throw new Error();
  }

  let changed = false;
  for (const app of ['sonarr', 'radarr']) {
    const entries = settings[app] ?? [];
    const key = process.env[`${app.toUpperCase()}_API_KEY`];
    if (!Array.isArray(entries) || !key) throw new Error();
    for (const entry of entries) {
      if (!entry || typeof entry !== 'object' || Array.isArray(entry)) throw new Error();
      if (entry.apiKey !== key) {
        entry.apiKey = key;
        changed = true;
      }
    }
  }
  if (!changed) return;

  const dir = fs.mkdtempSync(join(dirname(path), '.seerr-init-'));
  const temp = join(dir, 'settings.json');
  try {
    fs.writeFileSync(temp, JSON.stringify(settings, null, 2) + '\n', { flush: true });
    fs.chownSync(temp, metadata.uid, metadata.gid);
    fs.chmodSync(temp, metadata.mode & 0o7777);
    fs.renameSync(temp, path);
  } finally {
    fs.rmSync(dir, { recursive: true });
  }
}

try {
  patch(process.argv[2]);
} catch {
  // JSON parse errors can quote settings containing credentials.
  console.error('Could not patch Seerr API keys; check settings JSON and permissions.');
  process.exitCode = 1;
}
