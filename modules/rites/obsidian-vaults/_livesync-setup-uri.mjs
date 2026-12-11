// A one-time Setup URI for a livesync-cli daemon, built the way the plugin's
// own generator builds a CouchDB one (utils/setup/generate_setup_uri.ts:
// createCouchDBSettings, applyEncryptedVaultSettings, configureIdDerivation,
// encodeTimeBoundSetupURI), from the Commonlib the CLI ships. `livesync-cli
// setup` then writes the settings in the CLI's own format: it stores the ID key
// and the credentials encrypted, which a hand-written settings.json can't do.
//
// Plus `syncMaxSizeInMB: 20`, as livesync-setup-uri patches into the
// generator (docs/manual.md "Obsidian sync"). The devices' scheduling flags
// (periodicReplication, syncOnStart, ...) are left out: the daemon runs with
// --interval.
//
// Input, all required: LIVESYNC_HOST, LIVESYNC_USER, LIVESYNC_DB in the
// environment; LIVESYNC_PASS_FILE, LIVESYNC_PASSPHRASE_FILE and
// LIVESYNC_ID_KEY_FILE name files (credentials). The ID key file holds the
// recovery code, `sls-id-v1:` and 64 hex digits.
//
// Output on stdout: the URI's one-time passphrase on the first line, the URI
// on the second. Only the passphrase must stay secret: the URI is encrypted
// with it.
import { readFileSync } from "node:fs";
import { randomBytes } from "node:crypto";
import { createNewVaultSettings, PREFERRED_SETTING_SELF_HOSTED } from "@vrtmrz/livesync-commonlib/settings";
import { upsertRemoteConfigurationInPlace } from "@vrtmrz/livesync-commonlib/remote-configurations";
import { encodeTimeBoundSetupURI } from "@vrtmrz/livesync-commonlib/setup-uri";

function env(name) {
  const value = process.env[name]?.trim();
  if (!value) throw new Error(`${name} is required`);
  return value;
}
const file = (name) => {
  const value = readFileSync(env(name), "utf8").trim();
  if (!value) throw new Error(`${name} names an empty file`);
  return value;
};

const idCode = /^sls-id-v1:([0-9a-f]{64})$/u.exec(file("LIVESYNC_ID_KEY_FILE"));
if (!idCode) throw new Error("LIVESYNC_ID_KEY_FILE must hold a sls-id-v1 recovery code");

const settings = createNewVaultSettings();
Object.assign(settings, PREFERRED_SETTING_SELF_HOSTED, {
  couchDB_URI: env("LIVESYNC_HOST"),
  couchDB_USER: env("LIVESYNC_USER"),
  couchDB_PASSWORD: file("LIVESYNC_PASS_FILE"),
  couchDB_DBNAME: env("LIVESYNC_DB"),
  syncMaxSizeInMB: 20,
});
Object.assign(settings, {
  isConfigured: true,
  encrypt: true,
  passphrase: file("LIVESYNC_PASSPHRASE_FILE"),
  usePathObfuscation: true,
});
upsertRemoteConfigurationInPlace(settings, "couchdb", { activate: true });
Object.assign(settings, { idDerivationVersion: 1, idDerivationKey: idCode[1] });

const setupPassphrase = randomBytes(24).toString("base64url");
const { uri } = await encodeTimeBoundSetupURI(settings, setupPassphrase, {
  mode: "persistent",
  removeProperties: ["pluginSyncExtendedSetting", "doNotUseFixedRevisionForChunks"],
  skipDefaultValue: true,
});
process.stdout.write(`${setupPassphrase}\n${uri.trim()}\n`);
