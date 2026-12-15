// Verify changed image references from the committed PR merge result.
package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
)

const manifestsDir = "modules/noosphere/taghmata/nixidy/manifests/prod"

type platform struct {
	OS   string
	Arch string
}

var (
	supportedPlatforms = map[string]platform{
		"x86_64-linux":  {OS: "linux", Arch: "amd64"},
		"aarch64-linux": {OS: "linux", Arch: "arm64"},
	}

	// These are direct local publishes, not mirrored upstream refs. The untrusted
	// runner cannot reach Harbor or zot (both behind the Traefik VIP) or verify
	// Forgejo's first-party publisher. Keep checking their render/host config, but
	// leave image availability to the owner.
	firstParty = map[string]bool{
		"forge.ugalabugala.org/manjo/nopresh":         true,
		"harbor.noosphere.uk/pilot/api":               true,
		"zot.noosphere.uk/homelab/cnpg-backup-pruner": true,
		"zot.noosphere.uk/homelab/davical-go":         true,
		"zot.noosphere.uk/homelab/figcraft-server":    true,
	}

	allowedHosts = map[string]bool{
		"cerberus": true,
		"phalanx":  true,
	}

	digestRe    = regexp.MustCompile(`^sha256:[a-f0-9]{64}$`)
	imageNameRe = regexp.MustCompile(`^[A-Za-z0-9._:/-]+$`)
)

type cliOptions struct {
	base      string
	manifests bool
	hosts     []string
}

func parseArgs(args []string) (cliOptions, error) {
	var opts cliOptions
	var positional []string
	for i := 0; i < len(args); i++ {
		arg := args[i]
		switch {
		case arg == "--manifests":
			opts.manifests = true
		case arg == "--host":
			if i+1 >= len(args) {
				return opts, errors.New("--host requires a value")
			}
			i++
			h := args[i]
			if !allowedHosts[h] {
				return opts, fmt.Errorf("invalid --host %q (expected cerberus or phalanx)", h)
			}
			opts.hosts = append(opts.hosts, h)
		case strings.HasPrefix(arg, "--host="):
			h := strings.TrimPrefix(arg, "--host=")
			if !allowedHosts[h] {
				return opts, fmt.Errorf("invalid --host %q (expected cerberus or phalanx)", h)
			}
			opts.hosts = append(opts.hosts, h)
		case strings.HasPrefix(arg, "-"):
			return opts, fmt.Errorf("unknown flag: %s", arg)
		default:
			positional = append(positional, arg)
		}
	}
	if len(positional) != 1 {
		return opts, errors.New("usage: dependency-images <base> [--manifests] [--host cerberus|phalanx]")
	}
	opts.base = positional[0]
	return opts, nil
}

func runOutput(stdin []byte, env []string, name string, args ...string) ([]byte, error) {
	cmd := exec.Command(name, args...)
	if stdin != nil {
		cmd.Stdin = bytes.NewReader(stdin)
	}
	if env != nil {
		cmd.Env = env
	}
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		msg := strings.TrimSpace(stderr.String())
		if msg != "" {
			return nil, fmt.Errorf("%s %s: %w: %s", name, strings.Join(args, " "), err, msg)
		}
		return nil, fmt.Errorf("%s %s: %w", name, strings.Join(args, " "), err)
	}
	return stdout.Bytes(), nil
}

func manifestImages(blob []byte) (map[string]struct{}, error) {
	out, err := runOutput(
		blob,
		nil,
		"yq", "eval", "-o=json", "-I=0",
		`[select(.kind != "CustomResourceDefinition") | explode(.) | .. | select(kind == "map") | (.image, .imageName, .baseImage) | select(tag == "!!str" and . != "")]`,
		"-",
	)
	if err != nil {
		return nil, err
	}
	result := make(map[string]struct{})
	for _, line := range bytes.Split(out, []byte{'\n'}) {
		line = bytes.TrimSpace(line)
		if len(line) == 0 {
			continue
		}
		var refs []string
		if err := json.Unmarshal(line, &refs); err != nil {
			return nil, err
		}
		for _, ref := range refs {
			result[ref] = struct{}{}
		}
	}
	return result, nil
}

type refTarget struct {
	ref      string
	platform platform
}

func isYAMLPath(p string) bool {
	return strings.HasSuffix(p, ".yaml") || strings.HasSuffix(p, ".yml")
}

func changedManifests(base string) ([]refTarget, error) {
	// Compare refs per document file, not just the global pool of refs: a new
	// use in one workload shouldn't disappear because another already uses it.
	raw, err := runOutput(
		nil, nil,
		"git", "diff", "--find-renames", "--name-status", "--diff-filter=AMRT", "-z",
		base, "HEAD", "--", manifestsDir,
	)
	if err != nil {
		return nil, err
	}
	if len(raw) == 0 {
		return nil, nil
	}
	fields := bytes.Split(raw, []byte{0})
	if len(fields) > 0 && len(fields[len(fields)-1]) == 0 {
		fields = fields[:len(fields)-1]
	}

	var out []refTarget
	for i := 0; i < len(fields); {
		status := string(fields[i])
		i++
		if i >= len(fields) {
			return nil, errors.New("malformed git diff output")
		}
		oldPath := string(fields[i])
		i++
		newPath := oldPath
		if strings.HasPrefix(status, "R") {
			if i >= len(fields) {
				return nil, errors.New("malformed git rename output")
			}
			newPath = string(fields[i])
			i++
		}
		if !isYAMLPath(newPath) {
			continue
		}
		newBlob, err := runOutput(nil, nil, "git", "show", "HEAD:"+newPath)
		if err != nil {
			return nil, fmt.Errorf("cannot read images from %s: %w", newPath, err)
		}
		newRefs, err := manifestImages(newBlob)
		if err != nil {
			return nil, fmt.Errorf("cannot read images from %s: %w", newPath, err)
		}
		oldRefs := map[string]struct{}{}
		if status != "A" && isYAMLPath(oldPath) {
			oldBlob, err := runOutput(nil, nil, "git", "show", base+":"+oldPath)
			if err != nil {
				return nil, fmt.Errorf("cannot read images from %s: %w", newPath, err)
			}
			oldRefs, err = manifestImages(oldBlob)
			if err != nil {
				return nil, fmt.Errorf("cannot read images from %s: %w", newPath, err)
			}
		}
		for ref := range newRefs {
			if _, existed := oldRefs[ref]; !existed {
				// Taghmata's production nodes are x86_64-linux.
				out = append(out, refTarget{ref: ref, platform: supportedPlatforms["x86_64-linux"]})
			}
		}
	}
	return out, nil
}

type hostConfig struct {
	Platform string            `json:"platform"`
	Images   map[string]string `json:"images"`
}

func evalHostImages(flakeRef, host string) (hostConfig, error) {
	out, err := runOutput(
		nil, nil,
		"nix", "eval", "--no-update-lock-file", "--json",
		fmt.Sprintf("%s#nixosConfigurations.%s.config", flakeRef, host),
		"--apply",
		`c: { platform = c.nixpkgs.hostPlatform.system; images = builtins.mapAttrs (_: v: v.image) c.virtualisation.oci-containers.containers; }`,
	)
	if err != nil {
		return hostConfig{}, err
	}
	var cfg hostConfig
	if err := json.Unmarshal(out, &cfg); err != nil {
		return hostConfig{}, err
	}
	return cfg, nil
}

func changedHost(w io.Writer, base, host string) ([]refTarget, error) {
	fmt.Fprintf(w, "Evaluating the OCI container configuration on %s\n", host)
	cwd, err := os.Getwd()
	if err != nil {
		return nil, err
	}
	uri := (&url.URL{Scheme: "file", Path: cwd}).String()
	oldCfg, err := evalHostImages(fmt.Sprintf("git+%s?rev=%s", uri, base), host)
	if err != nil {
		return nil, err
	}
	newCfg, err := evalHostImages(".", host)
	if err != nil {
		return nil, err
	}
	var out []refTarget
	for container, ref := range newCfg.Images {
		if newCfg.Platform != oldCfg.Platform || ref != oldCfg.Images[container] {
			plat, ok := supportedPlatforms[newCfg.Platform]
			if !ok {
				return nil, fmt.Errorf("%s: unsupported OCI host system %s", host, newCfg.Platform)
			}
			out = append(out, refTarget{ref: ref, platform: plat})
		}
	}
	return out, nil
}

func splitRef(ref string) (repo string, tag string, hasTag bool, digest string, err error) {
	name, dig, hasAt := strings.Cut(ref, "@")
	if hasAt {
		if !digestRe.MatchString(dig) {
			return "", "", false, "", fmt.Errorf("%q: expected a sha256 manifest digest", ref)
		}
		digest = dig
	}
	colon := strings.LastIndexByte(name, ':')
	slash := strings.LastIndexByte(name, '/')
	if colon > slash {
		repo = name[:colon]
		tag = name[colon+1:]
		hasTag = true
	} else {
		repo = name
	}
	if repo == "" || (hasTag && tag == "") || !imageNameRe.MatchString(name) {
		return "", "", false, "", fmt.Errorf("%q: invalid image name or tag", ref)
	}
	return repo, tag, hasTag, digest, nil
}

func skopeoEnv(home string) []string {
	base := os.Environ()
	out := make([]string, 0, len(base)+2)
	for _, kv := range base {
		if strings.HasPrefix(kv, "HOME=") || strings.HasPrefix(kv, "XDG_CONFIG_HOME=") {
			continue
		}
		out = append(out, kv)
	}
	out = append(out, "HOME="+home, "XDG_CONFIG_HOME="+filepath.Join(home, ".config"))
	return out
}

type skopeoRunner func(home string, options []string, mode, reference string) ([]byte, error)

func execSkopeo(home string, options []string, mode, reference string) ([]byte, error) {
	args := []string{"--command-timeout", "60s"}
	args = append(args, options...)
	args = append(args,
		"inspect", "--no-creds", "--cert-dir", home, "--tls-verify=true",
		mode, "docker://"+reference,
	)
	return runOutput(nil, skopeoEnv(home), "skopeo", args...)
}

func inspectImage(w io.Writer, ref string, plats []platform, home string, runner skopeoRunner) error {
	repo, tag, hasTag, pin, err := splitRef(ref)
	if err != nil {
		return err
	}
	if firstParty[repo] {
		fmt.Fprintf(w, "First-party image %s: verify publisher and platforms manually (no registry access from PR CI)\n", ref)
		return nil
	}

	// Resolve the tag separately to catch a valid digest from the wrong tag
	// as well as a bad pin.
	var lookup string
	if pin != "" && !hasTag {
		lookup = repo + "@" + pin
	} else {
		t := tag
		if !hasTag {
			t = "latest"
		}
		lookup = repo + ":" + t
	}
	raw, err := runner(home, nil, "--raw", lookup)
	if err != nil {
		return err
	}
	sum := sha256.Sum256(raw)
	digest := "sha256:" + hex.EncodeToString(sum[:])
	if pin != "" && digest != pin {
		return fmt.Errorf("%s: %s resolved to %s, not %s", ref, lookup, digest, pin)
	}

	// Use the same immutable manifest for each platform. skopeo selects an
	// index entry; for a single manifest the platform overrides are ignored,
	// so verify the config itself even when skopeo reports success.
	sort.Slice(plats, func(i, j int) bool {
		if plats[i].OS != plats[j].OS {
			return plats[i].OS < plats[j].OS
		}
		return plats[i].Arch < plats[j].Arch
	})
	for _, p := range plats {
		fmt.Fprintf(w, "Checking %s (%s/%s, %s)\n", ref, p.OS, p.Arch, digest)
		cfgRaw, err := runner(home, []string{"--override-os", p.OS, "--override-arch", p.Arch}, "--config", repo+"@"+digest)
		if err != nil {
			return err
		}
		var cfg struct {
			OS           string `json:"os"`
			Architecture string `json:"architecture"`
		}
		if err := json.Unmarshal(cfgRaw, &cfg); err != nil {
			return err
		}
		if cfg.OS != p.OS || cfg.Architecture != p.Arch {
			return fmt.Errorf("%s: image is %s/%s, need %s/%s", ref, cfg.OS, cfg.Architecture, p.OS, p.Arch)
		}
	}
	return nil
}

func run(stdout io.Writer, args []string) error {
	opts, err := parseArgs(args)
	if err != nil {
		return err
	}

	refs := make(map[string]map[platform]struct{})
	addTargets := func(targets []refTarget) {
		for _, t := range targets {
			if refs[t.ref] == nil {
				refs[t.ref] = make(map[platform]struct{})
			}
			refs[t.ref][t.platform] = struct{}{}
		}
	}

	for _, host := range opts.hosts {
		targets, err := changedHost(stdout, opts.base, host)
		if err != nil {
			return err
		}
		addTargets(targets)
	}
	if opts.manifests {
		targets, err := changedManifests(opts.base)
		if err != nil {
			return err
		}
		addTargets(targets)
	}
	if len(refs) == 0 {
		fmt.Fprintln(stdout, "No changed image references.")
		return nil
	}

	home, err := os.MkdirTemp("", "dependency-images-*")
	if err != nil {
		return err
	}
	defer os.RemoveAll(home)

	// A per-user registries.conf takes precedence over system mirror
	// drop-ins; use upstream registries directly, not the cluster's Harbor.
	regFile := filepath.Join(home, ".config", "containers", "registries.conf")
	if err := os.MkdirAll(filepath.Dir(regFile), 0o755); err != nil {
		return err
	}
	if err := os.WriteFile(regFile, nil, 0o644); err != nil {
		return err
	}

	sortedRefs := make([]string, 0, len(refs))
	for ref := range refs {
		sortedRefs = append(sortedRefs, ref)
	}
	sort.Strings(sortedRefs)
	for _, ref := range sortedRefs {
		plats := make([]platform, 0, len(refs[ref]))
		for p := range refs[ref] {
			plats = append(plats, p)
		}
		if err := inspectImage(stdout, ref, plats, home, execSkopeo); err != nil {
			return err
		}
	}
	return nil
}

func main() {
	if err := run(os.Stdout, os.Args[1:]); err != nil {
		fmt.Fprintf(os.Stderr, "Dependency image check failed: %v\n", err)
		os.Exit(1)
	}
}
