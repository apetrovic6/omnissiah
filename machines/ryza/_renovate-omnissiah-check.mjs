// From the repository root, with the nixpkgs renovate and nodejs packages in PATH:
//   config=$(mktemp)
//   nix eval --impure --json --expr '
//     let settings = import ./machines/ryza/_renovate-omnissiah-config.nix;
//         artifactCommand = "/nix/store/00000000000000000000000000000000-renovate-artifacts/bin/renovate-artifacts";
//     in builtins.listToAttrs (map (phase: { name = phase; value = settings { inherit artifactCommand phase; }; }) [ "pilot" "images" "tofu" ])
//   ' > "$config"
//   node machines/ryza/_renovate-omnissiah-check.mjs "$config" \
//     "$(dirname "$(readlink -f "$(command -v renovate)")")/../lib/node_modules/renovate"
//   rm "$config"
// Uses Renovate's own extractors, template compiler and package-rule matcher.
// Does not contact a forge, registry or broker.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const [configFile, renovateDir, fileList] = process.argv.slice(2);
const phases = JSON.parse(readFileSync(configFile, 'utf8'));
const load = (name) => import(pathToFileURL(resolve(renovateDir, 'dist', `${name}.js`)));
const [
  { getConfig }, { GlobalConfig }, { mergeChildConfig },
  { getMatchingFiles }, { extractPackageFile: extractRegex }, actions,
  { applyPackageRules }, { compile }, { generateBranchName },
  { get: getVersioning }, { matchRegexOrGlob },
] = await Promise.all([
  'config/defaults', 'config/global', 'config/utils',
  'workers/repository/extract/file-match', 'modules/manager/custom/regex/index',
  'modules/manager/github-actions/index', 'util/package-rules/index',
  'util/template/index', 'workers/repository/updates/branch-name',
  'modules/versioning/index', 'util/string-match',
].map(load));
GlobalConfig.set({ localDir: process.cwd(), platform: 'forgejo' });

const apps = 'modules/taghmata/nixidy/apps/';
const host = 'machines/phalanx/vllm.nix';
const providerFile = 'modules/taghmata/tofunix.nix';
const manifests = 'modules/noosphere/taghmata/nixidy/manifests/prod/';
const paths = fileList
  ? readFileSync(fileList, 'utf8')
  : execFileSync('git', ['ls-files', '-z', '--cached', '--others', '--exclude-standard'], { encoding: 'utf8' });
const files = paths.split('\0').filter(Boolean);
const source = (path) => readFileSync(path, 'utf8');

function extract(manager, phase, candidates = files, read = source) {
  const config = { ...phases[phase], ...manager, manager: 'regex' };
  return getMatchingFiles(config, candidates).flatMap((packageFile) =>
    (extractRegex(read(packageFile), packageFile, config)?.deps ?? []).map((dep) => ({
      ...dep, manager: 'regex', packageFile,
    })),
  );
}

const [literal, repositories, ...individualTags] = phases.images.customManagers;
const literalDeps = extract(literal, 'images');
const repositoryDeps = extract(repositories, 'images');
const tagDeps = individualTags.flatMap((manager) => extract(manager, 'images'));
const [providers] = phases.tofu.customManagers.filter((manager) => manager.datasourceTemplate === 'terraform-provider');
const providerDeps = extract(providers, 'tofu');

function assertLocations(deps, expected) {
  assert.deepEqual(deps.map(({ packageFile, depName }) => `${packageFile.slice(apps.length)} ${depName}`).sort(), expected.sort());
}
assertLocations(literalDeps, [
  'augur/glances/default.nix glanceapp/glance',
  'cogitator/adventurelog/default.nix ghcr.io/seanmorley15/adventurelog',
  'cogitator/anchor/default.nix ghcr.io/zhfahim/anchor',
  'cogitator/kaneo/default.nix amazon/aws-cli',
  'cogitator/kitchenowl/default.nix tombursch/kitchenowl',
  'cogitator/memos/default.nix python',
  'cogitator/memos/default.nix ghcr.io/usememos/memos',
  'cogitator/memos/default.nix amazon/aws-cli',
  'cogitator/moodist/default.nix ghcr.io/remvze/moodist',
  'cogitator/obsidian/default.nix curlimages/curl',
  'datavault/garage-operator/_block-census.nix docker.io/library/busybox',
  'datavault/garage-operator/_cluster-backup/default.nix dxflrs/garage',
  'datavault/garage-operator/_cluster-main/default.nix dxflrs/garage',
  'lexicanum/searxng/default.nix docker.io/searxng/searxng',
  'librarium/tautulli/default.nix docker.io/tautulli/tautulli',
  'munitorum/yarr/_exportarr/default.nix ghcr.io/onedr0p/exportarr',
  'munitorum/yarr/_maintainerr/default.nix ghcr.io/maintainerr/maintainerr',
  'munitorum/yarr/_recyclarr/default.nix ghcr.io/recyclarr/recyclarr',
  'munitorum/yarr/_decluttarr/default.nix ghcr.io/manimatter/decluttarr',
  'munitorum/yarr/_aurral/default.nix ghcr.io/lklynet/aurral',
  'munitorum/yarr/_sabnzbd/default.nix docker.io/library/busybox',
  'munitorum/yarr/_sabnzbd/default.nix lscr.io/linuxserver/sabnzbd',
  'munitorum/yarr/default.nix lscr.io/linuxserver/radarr',
  'munitorum/yarr/default.nix lscr.io/linuxserver/sonarr',
  'munitorum/yarr/_chaptarr/default.nix chaptarr/chaptarr',
  'munitorum/yarr/_chaptarr/default.nix python',
  'munitorum/yarr/default.nix lscr.io/linuxserver/lidarr',
  'munitorum/yarr/default.nix lscr.io/linuxserver/prowlarr',
  'munitorum/yarr/default.nix lscr.io/linuxserver/bazarr',
  'pharos/kanidm/_whoami.nix docker.io/library/busybox',
  'pharos/kanidm/default.nix kanidm/server',
  'scriptorium/zot/default.nix ghcr.io/project-zot/zot-linux-amd64',
]);
assertLocations(repositoryDeps, [
  'cogitator/obsidian/default.nix busybox',
  'cogitator/obsidian/default.nix couchdb',
  'munitorum/yarr/_seerr/default.nix seerr/seerr',
]);
assertLocations(tagDeps, [
  'cogitator/kaneo/default.nix ghcr.io/usekaneo/kaneo',
  'enginarium/redis-operator/default.nix quay.io/opstree/redis-operator',
  'pharos/pocket-id/default.nix ghcr.io/pocket-id/pocket-id',
]);
assert.deepEqual(providerDeps.map(({ depName }) => depName).sort(), [
  'adyxax/forgejo', 'carlpett/sops', 'devopsarr/prowlarr', 'devopsarr/radarr',
  'devopsarr/seerr', 'devopsarr/sonarr', 'go-gitea/gitea',
  'hashicorp/kubernetes', 'hashicorp/local', 'integrations/github', 'pocket-id/pocketid',
]);
for (const dep of providerDeps) {
  assert.equal(dep.packageFile, providerFile);
  assert.deepEqual(dep.registryUrls, ['https://registry.opentofu.org/']);
}

// Probe exact manager scopes with otherwise matching text. Real-tree counts above
// also rule out digest-only Excalidraw, first-party images,
// interpolation, paired Redis/Sentinel and the CNPG imageName declarations.
const otherApp = `${apps}fabricata/pilot/default.nix`;
assert.deepEqual(extract(repositories, 'images', [otherApp], () => 'repository = "example/image";\ntag = "1.2.3";'), []);
for (const manager of individualTags) {
  assert.deepEqual(extract(manager, 'images', [otherApp], () => 'image.tag = "1.2.3";'), []);
}
assert.deepEqual(extract(providers, 'images', [providerFile]), []);
assert.deepEqual(extract(providers, 'tofu', ['modules/taghmata/_tofunix/conduits.nix'], () => '"team/provider" = {\nversion = "1.2.3";'), []);
const seed = () => 'image = "vllm/vllm-openai:v0.18.0-cu130";';
const [hostDep] = extract(literal, 'images', [host], seed);
assert.equal(hostDep.currentValue, 'v0.18.0-cu130');
assert.deepEqual(extract(phases.pilot.customManagers[0], 'pilot', [host], seed), []);
assert.deepEqual(extract(literal, 'images', ['machines/cerberus/nopresh.nix'], seed), []);

// Exercise replacement of the actual match token (including CRLF/indentation)
// and parse it again, including a port-qualified upstream registry.
const imagePath = literalDeps[0].packageFile;
const digest = `sha256:${'a'.repeat(64)}`;
const nextDigest = `sha256:${'b'.repeat(64)}`;
const imageText = 'name = "worker";\r\n\timage = "example.org:5000/org/worker:1.2.3";\r\n';
const [baseImage] = extract(literal, 'images', [imagePath], () => imageText);
function replaceImage(text, dep, update) {
  return text.replace(dep.replaceString, compile(literal.autoReplaceStringTemplate, { ...dep, ...update }, false));
}
const pinned = replaceImage(imageText, baseImage, { newValue: '1.2.3', newDigest: digest });
assert.equal(pinned, imageText.replace('1.2.3', `1.2.3@${digest}`));
const [pinnedDep] = extract(literal, 'images', [imagePath], () => pinned);
assert.equal(pinnedDep.currentDigest, digest);
const updated = replaceImage(pinned, pinnedDep, { newValue: '1.2.4', newDigest: nextDigest });
assert.equal(updated, pinned.replace(`1.2.3@${digest}`, `1.2.4@${nextDigest}`));
assert.equal(replaceImage(pinned, pinnedDep, { newValue: '1.2.4' }), pinned);

const defaults = getConfig();
function policy(phase, dep, updateType) {
  const repo = mergeChildConfig(defaults, phases[phase]);
  const config = mergeChildConfig(repo, repo[updateType] ?? {});
  return applyPackageRules({ ...config, ...dep, packageName: dep.packageName ?? dep.depName, updateType });
}
const images = [...literalDeps, ...repositoryDeps, ...tagDeps];
const pilotDeps = [];
for (const dep of images) if ((await policy('pilot', dep, 'patch')).enabled) pilotDeps.push(dep);
assertLocations(pilotDeps, [
  'cogitator/obsidian/default.nix busybox',
  'lexicanum/searxng/default.nix docker.io/searxng/searxng',
]);
const byName = (name) => images.find(({ depName }) => depName === name);
const searxng = byName('docker.io/searxng/searxng');
const calendar = await policy('pilot', searxng, 'major');
assert.equal(calendar.dependencyDashboardApproval, false);
assert.equal(calendar.separateMajorMinor, false);
const dates = getVersioning(calendar.versioning);
assert.ok(dates.isGreaterThan('2027.1.1-0000000', '2026.12.31-fffffff'));
assert.ok(dates.equals('2027.1.1-0000000', '2027.1.1-fffffff'));
assert.equal(dates.isValid('latest'), false);

const couchdb = await policy('images', byName('couchdb'), 'patch');
assert.ok(matchRegexOrGlob('3.5.99', couchdb.allowedVersions));
assert.ok(!matchRegexOrGlob('3.6.0', couchdb.allowedVersions));
assert.equal(couchdb.pinDigests, false);
const lidarr = await policy('images', byName('lscr.io/linuxserver/lidarr'), 'major');
assert.ok(!matchRegexOrGlob('8.1.2135', lidarr.allowedVersions));
assert.ok(matchRegexOrGlob('4.0.0', lidarr.allowedVersions));
for (const depName of [
  'dxflrs/garage', 'ghcr.io/usekaneo/kaneo', 'ghcr.io/usememos/memos',
  'ghcr.io/pocket-id/pocket-id', 'quay.io/opstree/redis-operator',
]) {
  assert.equal((await policy('images', byName(depName), 'patch')).enabled, false, depName);
}
// The whole media stack gets update pull requests, majors only on approval.
const media = images.filter(({ packageFile }) => /\/(munitorum\/yarr|librarium\/tautulli)\//.test(packageFile));
for (const depName of ['docker.io/tautulli/tautulli', 'seerr/seerr', 'lscr.io/linuxserver/radarr']) assert.ok(media.includes(byName(depName)), depName);
for (const dep of media) {
  assert.equal((await policy('images', dep, 'patch')).enabled, true, dep.depName);
  const major = await policy('images', dep, 'major');
  assert.equal(major.enabled, true, dep.depName);
  assert.equal(major.dependencyDashboardApproval, true, dep.depName);
}
for (const depName of ['codeberg.org/forgejo/forgejo', 'ghcr.io/cloudnative-pg/cloudnative-pg', 'ghcr.io/cloudnative-pg/postgresql', 'postgres']) {
  const dep = { ...searxng, depName };
  assert.equal((await policy('images', dep, 'major')).enabled, false, depName);
  assert.equal((await policy('images', dep, 'patch')).enabled, true, depName);
}
// searxng no longer runs valkey; keep the valkey rule covered with a stand-in.
const valkey = { ...searxng, depName: 'docker.io/valkey/valkey' };
for (const type of ['major', 'pinDigest', 'digest']) assert.equal((await policy('images', valkey, type)).enabled, false);
assert.equal((await policy('images', valkey, 'patch')).pinDigests, false);

const branch = (config) => {
  const update = { ...config, depNameSanitized: config.depName.replaceAll('/', '-'), newMajor: 99, newMinor: 1, newValue: '99.1.0' };
  generateBranchName(update);
  return update.branchName;
};
const [kaneoAws, memosAws] = images.filter(({ depName }) => depName === 'amazon/aws-cli');
assert.notEqual(branch(await policy('images', kaneoAws, 'major')), branch(await policy('images', memosAws, 'major')));
assert.equal(branch(await policy('images', byName('curlimages/curl'), 'pinDigest')), branch(couchdb));
assert.notEqual(branch(await policy('images', byName('curlimages/curl'), 'major')), branch(couchdb));
assert.equal(branch(calendar), branch(await policy('pilot', searxng, 'patch')));

function artifactPaths(task, candidates) {
  const { fileFilters, executionMode } = task;
  assert.equal(executionMode, 'branch');
  return candidates.filter((path) => fileFilters.some((pattern) => matchRegexOrGlob(path, pattern)));
}
assert.match(calendar.postUpgradeTasks.commands[0], /\/bin\/renovate-artifacts render$/);
assert.deepEqual(artifactPaths(calendar.postUpgradeTasks, [
  `${manifests}searxng/service.yaml`, `${manifests}searxng/not-yaml.json`,
  `${manifests.replace('/prod/', '/dev/')}searxng/service.yaml`, searxng.packageFile,
]), [`${manifests}searxng/service.yaml`]);
assert.equal((await policy('images', hostDep, 'patch')).postUpgradeTasks.commands.length, 0);
const [majorZero] = providerDeps.filter(({ currentValue }) => currentValue.startsWith('0.'));
const providerPatch = await policy('tofu', majorZero, 'patch');
assert.equal(providerPatch.enabled, true);
assert.equal(providerPatch.dependencyDashboardApproval, true);
assert.equal(providerPatch.separateMinorPatch, true);
assert.equal((await policy('tofu', majorZero, 'minor')).enabled, false);
assert.equal((await policy('tofu', providerDeps[0], 'major')).enabled, false);
assert.match(providerPatch.postUpgradeTasks.commands[0], /\/bin\/renovate-artifacts tofu$/);
assert.deepEqual(artifactPaths(providerPatch.postUpgradeTasks, [providerFile, '.terraform.lock.hcl', 'flake.lock', 'sub/.terraform.lock.hcl']), [providerFile, '.terraform.lock.hcl']);

assert.ok(!phases.pilot.enabledManagers.includes('github-actions'));
assert.ok(phases.images.enabledManagers.includes('github-actions'));
const workflowConfig = mergeChildConfig(mergeChildConfig(actions.defaultConfig, phases.images), phases.images['github-actions']);
const workflowPaths = getMatchingFiles({ ...workflowConfig, manager: 'github-actions' }, [...files, '.github/workflows/ignored.yml', '.forgejo/workflows/nested/ignored.yml', '.forgejo/actions/ignored.yml']);
const checkoutSites = [];
for (const path of workflowPaths) {
  const deps = (await actions.extractPackageFile(source(path), path, workflowConfig))?.deps ?? [];
  for (const dep of deps.filter(({ depName }) => depName === 'actions/checkout')) {
    checkoutSites.push(path);
    const action = await policy('images', { ...dep, manager: 'github-actions', packageFile: path }, 'pinDigest');
    assert.equal(action.pinDigests, true);
    assert.equal(action.postUpgradeTasks.commands.length, 0);
    const sha = 'a'.repeat(40);
    assert.match(compile(dep.autoReplaceStringTemplate, { ...dep, newDigest: sha, newValue: 'v4.2.2' }), new RegExp(`^actions/checkout@${sha}[ \\t]+# v4\\.2\\.2$`));
  }
}
assert.deepEqual(checkoutSites.sort(), [
  ...Array(5).fill('.forgejo/workflows/machines.yml'),
  '.forgejo/workflows/secret-scan.yml',
]);
console.log('omnissiah Renovate extraction and policy fixtures passed');
