"""Check production fetch metadata (no network); emit a host/source inventory."""

import json
from pathlib import Path
import shlex
import sys
from urllib.parse import urlsplit

from egress import approved, oci_bearer_allowed

# Helm indexes are upstream data: the source of a pinned chart's archive and
# its redirects are not present in the derivation. These routes were observed
# by fetching each index's pinned entry and probing the archive redirects.
# Retain the alternate GitHub release CDN as well as today's release-assets.
GITHUB_RELEASE = ('github.com', 'release-assets.githubusercontent.com', 'objects.githubusercontent.com')
INDEX_ENDPOINTS = {
    'https://anza-labs.github.io/charts': GITHUB_RELEASE,
    'https://apache.github.io/couchdb-helm': GITHUB_RELEASE,
    'https://charts.jetstack.io': (),  # Relative chart URL on the index host.
    'https://charts.longhorn.io': GITHUB_RELEASE,
    'https://cloudnative-pg.github.io/charts': ('cloudnative-pg.io', *GITHUB_RELEASE),
    'https://cloudnative-pg.io/charts': GITHUB_RELEASE,
    'https://emberstack.github.io/helm-charts': (),
    'https://grafana.github.io/helm-charts': GITHUB_RELEASE,
    'https://haproxytech.github.io/helm-charts': GITHUB_RELEASE,
    'https://helm.goharbor.io': (),
    'https://helm.noste.dev': GITHUB_RELEASE,
    'https://isindir.github.io/sops-secrets-operator': (),
    'https://jordan-dalby.github.io/ByteStash': (),
    'https://karakeep-app.github.io/helm-charts': GITHUB_RELEASE,
    'https://kubernetes-sigs.github.io/metrics-server': GITHUB_RELEASE,
    'https://metallb.github.io/metallb': GITHUB_RELEASE,
    'https://oauth2-proxy.github.io/manifests': GITHUB_RELEASE,
    'https://ot-container-kit.github.io/helm-charts': GITHUB_RELEASE,
    'https://prometheus-community.github.io/helm-charts': GITHUB_RELEASE,
}

# WWW-Authenticate realms and blob redirect hosts discovered with anonymous
# v2 manifest requests and ranged GETs (HEAD alone misses GHCR's redirects).
OCI_ENDPOINTS = {
    'code.forgejo.org': ('https://code.forgejo.org/v2/token', ()),
    'ghcr.io': ('https://ghcr.io/token', ('pkg-containers.githubusercontent.com',)),
}


def endpoints(source):
    if source.get('local'):
        return
    if 'locked' in source:
        locked = source['locked']
        if locked['type'] == 'github':
            repo = f"{locked['owner']}/{locked['repo']}"
            rev = locked['rev']
            yield 'flake tarball API', f'https://api.github.com/repos/{repo}/tarball/{rev}'
            yield 'flake tarball CDN', f'https://codeload.github.com/{repo}/legacy.tar.gz/{rev}'
        elif 'url' in locked:
            yield 'locked flake input', locked['url']
        else:
            raise ValueError(f"unknown locked input type {locked['type']!r} ({source['input']})")
        return

    urls = source['urls']
    if isinstance(urls, str):
        urls = urls.split()
    if urls:
        for url in urls:
            yield 'fixed-output fetch', url
        return

    # The current Helm FODs do not export repo metadata. Read their actual pull
    # arguments (including local custom Helm fetches), not their store names.
    lines = source['installPhase'].replace('\\\n', '').splitlines()
    pulls = [shlex.split(line) for line in lines if '/bin/helm pull ' in line]
    if len(pulls) != 1:
        raise ValueError(f"cannot inventory {source['name']}: expected fetch URLs or one Helm pull")
    [args] = pulls
    if '--version' not in args or args.index('--version') + 1 == len(args):
        raise ValueError(f"invalid Helm version in {source['name']}")
    version = args[args.index('--version') + 1]
    if '--repo' in args:
        i = args.index('--repo')
        repo, chart = args[i + 1:i + 3]
        repo = repo.rstrip('/')
        yield f'Helm index ({chart}@{version})', f'{repo}/index.yaml'
        if repo not in INDEX_ENDPOINTS:
            raise ValueError(f'no chart archive/redirect evidence for {repo}')
        for host in INDEX_ENDPOINTS[repo]:
            yield f'Helm archive/redirect ({chart}@{version})', f'https://{host}'
        return

    [ref] = [arg for arg in args if arg.startswith('oci://')]
    registry = hostname(ref, scheme='oci')
    path = urlsplit(ref).path
    yield f'OCI chart ({version})', ref
    if registry not in OCI_ENDPOINTS:
        raise ValueError(f'no OCI auth/blob endpoint evidence for {registry}')
    if not oci_bearer_allowed(registry, f'/v2{path}/manifests/{version}'):
        raise ValueError(f'OCI proxy will strip the anonymous bearer token for {ref}')
    auth, blobs = OCI_ENDPOINTS[registry]
    yield 'OCI token realm', auth
    for host in blobs:
        yield 'OCI blob redirect', f'https://{host}'


def hostname(url, scheme='https'):
    parts = urlsplit(url)
    if parts.scheme != scheme or parts.hostname is None or parts.username is not None or parts.port not in (None, 443):
        raise ValueError(f'unsupported egress URL: {url}')
    return parts.hostname


def main(inventory):
    hosts = {}
    errors = []
    for source in inventory:
        origin = source['origin']
        try:
            for kind, url in endpoints(source):
                scheme = 'oci' if kind.startswith('OCI chart (') else 'https'
                host = hostname(url, scheme)
                if not approved(host):
                    errors.append(f'{origin}: egress denies {host} ({kind}: {url})')
                hosts.setdefault(host, set()).add(f'{origin}\t{kind}\t{url}')
        except ValueError as error:
            errors.append(f'{origin}: {error}')
    if errors:
        raise SystemExit('\n'.join(errors))
    for host, sources in sorted(hosts.items()):
        for source in sorted(sources):
            print(f'{host}\t{source}')


if __name__ == '__main__':
    main(json.loads(Path(sys.argv[1]).read_text()))
