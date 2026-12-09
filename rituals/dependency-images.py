"""Verify changed image references from the committed PR merge result."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess as sp
import sys
import tempfile


MANIFESTS = "modules/noosphere/taghmata/nixidy/manifests/prod"
PLATFORMS = {"x86_64-linux": ("linux", "amd64"), "aarch64-linux": ("linux", "arm64")}
# These are direct local publishes, not mirrored upstream refs. The untrusted
# runner cannot reach Harbor or verify Forgejo's first-party publisher. Keep
# checking their render/host config, but leave image availability to the owner.
FIRST_PARTY = {
    "forge.ugalabugala.org/manjo/nopresh",
    "harbor.noosphere.uk/davical/davical-go",
    "harbor.noosphere.uk/pilot/api",
}


def output(*args, **kwargs):
    return sp.check_output(args, **kwargs)


def manifest_images(blob):
    arrays = output(
        "yq", "eval", "-o=json", "-I=0",
        '[select(.kind != "CustomResourceDefinition") | explode(.) | .. | select(kind == "map")'
        ' | (.image, .imageName, .baseImage) | select(tag == "!!str" and . != "")]',
        "-", input=blob,
    )
    return {image for line in arrays.splitlines() for image in json.loads(line)}


def changed_manifests(base):
    # Compare refs per document file, not just the global pool of refs: a new
    # use in one workload shouldn't disappear because another already uses it.
    raw = output("git", "diff", "--find-renames", "--name-status", "--diff-filter=AMRT", "-z",
                 base, "HEAD", "--", MANIFESTS)
    fields = iter(os.fsdecode(raw).split("\0")[:-1])
    for status in fields:
        old_path = path = next(fields)
        if status.startswith("R"):
            path = next(fields)
        if not path.endswith((".yaml", ".yml")):
            continue
        try:
            new = manifest_images(output("git", "show", f"HEAD:{path}"))
            old = set()
            if status != "A" and old_path.endswith((".yaml", ".yml")):
                old = manifest_images(output("git", "show", f"{base}:{old_path}"))
        except (ValueError, sp.CalledProcessError) as err:
            raise ValueError(f"cannot read images from {path}: {err}") from err
        for ref in new - old:
            yield ref, PLATFORMS["x86_64-linux"]  # Taghmata's production nodes.


def host_images(flake, host):
    return json.loads(output(
        "nix", "eval", "--no-update-lock-file", "--json", f"{flake}#nixosConfigurations.{host}.config",
        "--apply", "c: { platform = c.nixpkgs.hostPlatform.system;"
        " images = builtins.mapAttrs (_: v: v.image) c.virtualisation.oci-containers.containers; }",
    ))


def changed_host(base, host):
    print(f"Evaluating the OCI container configuration on {host}", flush=True)
    old = host_images(f"git+{Path.cwd().as_uri()}?rev={base}", host)
    new = host_images(".", host)
    for container, ref in new["images"].items():
        if new["platform"] != old["platform"] or ref != old["images"].get(container):
            try:
                platform = PLATFORMS[new["platform"]]
            except KeyError as err:
                raise ValueError(f"{host}: unsupported OCI host system {new['platform']}") from err
            yield ref, platform


def split_ref(ref):
    name, at, digest = ref.partition("@")
    if at and not re.fullmatch(r"sha256:[a-f0-9]{64}", digest):
        raise ValueError(f"{ref!r}: expected a sha256 manifest digest")
    if name.rfind(":") > name.rfind("/"):
        repo, tag = name.rsplit(":", 1)
    else:
        repo, tag = name, None
    if not repo or tag == "" or not re.fullmatch(r"[A-Za-z0-9._:/-]+", name):
        raise ValueError(f"{ref!r}: invalid image name or tag")
    return repo, tag, digest or None


def inspect_image(ref, platforms, home):
    repo, tag, pin = split_ref(ref)
    if repo in FIRST_PARTY:
        print(f"First-party image {ref}: verify publisher and platforms manually (no registry access from PR CI)")
        return

    def inspect(reference, mode, *options):
        return output(
            "skopeo", "--command-timeout", "60s", *options,
            "inspect", "--no-creds", "--cert-dir", home, "--tls-verify=true", mode, f"docker://{reference}",
            env={**os.environ, "HOME": home, "XDG_CONFIG_HOME": f"{home}/.config"},
        )

    # Resolve the tag separately to catch a valid digest from the wrong tag
    # as well as a bad pin.
    lookup = f"{repo}@{pin}" if pin and tag is None else f"{repo}:{tag or 'latest'}"
    raw = inspect(lookup, "--raw")
    digest = "sha256:" + hashlib.sha256(raw).hexdigest()
    if pin and digest != pin:
        raise ValueError(f"{ref}: {lookup} resolved to {digest}, not {pin}")

    # Use the same immutable manifest for each platform. skopeo selects an
    # index entry; for a single manifest the platform overrides are ignored,
    # so verify the config itself even when skopeo reports success.
    for os_name, arch in sorted(platforms):
        print(f"Checking {ref} ({os_name}/{arch}, {digest})", flush=True)
        config = json.loads(inspect(f"{repo}@{digest}", "--config", "--override-os", os_name, "--override-arch", arch))
        actual = config.get("os"), config.get("architecture")
        if actual != (os_name, arch):
            raise ValueError(f"{ref}: image is {actual[0]}/{actual[1]}, need {os_name}/{arch}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("base")
    parser.add_argument("--manifests", action="store_true")
    parser.add_argument("--host", choices=("cerberus", "phalanx"), action="append", default=[])
    args = parser.parse_args()

    refs = {}
    changes = [changed_host(args.base, host) for host in args.host]
    if args.manifests:
        changes.append(changed_manifests(args.base))
    for change in changes:
        for ref, platform in change:
            refs.setdefault(ref, set()).add(platform)
    if not refs:
        print("No changed image references.")
        return

    with tempfile.TemporaryDirectory() as home:
        # A per-user registries.conf takes precedence over system mirror
        # drop-ins; use upstream registries directly, not the cluster's Harbor.
        registries = Path(home, ".config/containers/registries.conf")
        registries.parent.mkdir(parents=True)
        registries.touch()
        for ref, platforms in sorted(refs.items()):
            inspect_image(ref, platforms, home)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, sp.CalledProcessError) as err:
        sys.exit(f"Dependency image check failed: {err}")
