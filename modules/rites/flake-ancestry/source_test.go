package main

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"
)

func TestNormalizePublicLockSources(t *testing.T) {
	const clanRev = "d31eeee35fb0b08f9667c1738c1217e1ba520f8d"
	const nixRev = "f13cc2263db2091fb4650f8029eb334455cbde33"
	for _, tc := range []struct {
		name string
		lock lockedSource
		want string
	}{
		{"magos-github", lockedSource{Type: "github", Owner: "apetrovic6", Repo: "magos", Rev: revA}, "https://github.com/apetrovic6/magos"},
		{"magos-git", lockedSource{Type: "git", URL: "https://github.com/Apetrovic6/magos.git", Rev: revA}, "https://github.com/apetrovic6/magos"},
		{"cuda", lockedSource{Type: "git", URL: "https://forge.ugalabugala.org/manjo/cuda-packages", Rev: revA}, "https://forge.ugalabugala.org/manjo/cuda-packages"},
		{"pilot", lockedSource{Type: "git", URL: "git+https://forge.ugalabugala.org/manjo/pilot.git", Rev: revA}, "https://forge.ugalabugala.org/manjo/pilot"},
		{"rust-app-template", lockedSource{Type: "git", URL: "https://forge.ugalabugala.org/manjo/rust-app-template", Rev: revA}, "https://forge.ugalabugala.org/manjo/rust-app-template"},
		{"synology", lockedSource{Type: "git", URL: "https://forge.ugalabugala.org/manjo/terraform-provider-synology", Rev: revA}, "https://forge.ugalabugala.org/manjo/terraform-provider-synology"},
		{"other-forgejo", lockedSource{Type: "git", URL: "https://forge.noosphere.uk/manjo/sabnzbd-tui", Rev: revA}, "https://forge.noosphere.uk/manjo/sabnzbd-tui"},
		{"tofunix", lockedSource{Type: "gitlab", Owner: "TECHNOFAB", Repo: "tofunix", Rev: revA}, "https://gitlab.com/TECHNOFAB/tofunix"},
		{"gnome-shell", lockedSource{Type: "gitlab", Host: "gitlab.gnome.org", Owner: "GNOME", Repo: "gnome-shell", Rev: revA}, "https://gitlab.gnome.org/GNOME/gnome-shell"},
		{"spectrum", lockedSource{Type: "git", URL: "https://spectrum-os.org/git/spectrum", Rev: revA}, "https://spectrum-os.org/git/spectrum"},
		{"clan-archive", lockedSource{Type: "tarball", URL: "https://git.clan.lol/api/v1/repos/clan/clan-core/archive/" + clanRev + ".tar.gz", Rev: clanRev}, "https://git.clan.lol/clan/clan-core"},
		{"clan-direct-archive", lockedSource{Type: "tarball", URL: "https://git.clan.lol/clan/clan-core/archive/" + clanRev + ".tar.gz", Rev: clanRev}, "https://git.clan.lol/clan/clan-core"},
		{"flake-compat", lockedSource{Type: "tarball", URL: "https://api.flakehub.com/f/pinned/edolstra/flake-compat/1.1.0/01948eb7-9cba-704f-bbf3-3fa956735b52/source.tar.gz", Rev: "ff81ac966bb2cae68946d5ed5fc4994f96d0ffec"}, "https://github.com/edolstra/flake-compat"},
		{"nixvirt", lockedSource{Type: "tarball", URL: "https://api.flakehub.com/f/pinned/AshleyYakeley/NixVirt/0.6.0/0197059a-e45f-7446-86b5-411ccc894ab0/source.tar.gz", Rev: "5dfe108fd859b122f9a96981cb6bc12297653d6c"}, "https://github.com/ashleyyakeley/nixvirt"},
		{"nix-release", lockedSource{Type: "tarball", URL: "https://releases.nixos.org/nixos/unstable/nixos-27.05pre1137158.f13cc2263db2/nixexprs.tar.xz", Rev: nixRev}, "https://github.com/nixos/nixpkgs"},
		{"nix-channel", lockedSource{Type: "tarball", URL: "https://channels.nixos.org/nixos-unstable/nixexprs.tar.xz", Rev: nixRev}, "https://github.com/nixos/nixpkgs"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got := tc.lock.normalize()
			if !got.public || got.source != tc.want || got.rev != tc.lock.Rev || got.problem != "" {
				t.Fatalf("normalize %s: %+v, want %s", tc.name, got, tc.want)
			}
		})
	}
}

func TestDoNotRelayUntrustedURLs(t *testing.T) {
	for _, url := range []string{
		"file:///tmp/project", "ssh://github.com/example/project", "https://github.com:443/example/project",
		"https://fake-test-credential@github.com/example/project", "https://github.com.example.com/example/project",
		"https://github.com/example/project?token=fake-test-credential", "https://github.com/example%2fother/project",
		"https://gitlab.com/group%2fsubgroup/project",
		"https://gitlab.com/example/../project", "https://spectrum-os.org/git/not-spectrum",
	} {
		got := (lockedSource{Type: "git", URL: url, Rev: revA}).normalize()
		if got.public || !strings.HasPrefix(got.source, "unsupported:") || strings.Contains(got.tuple(), "fake-test-credential") {
			t.Errorf("unsafe normalization for %s: %+v", url, got)
		}
	}
}

const (
	fixtureFlakeHubOld = "https://api.flakehub.com/f/pinned/example/project/1.0.0/01948eb7-9cba-704f-bbf3-3fa956735b52/source.tar.gz"
	fixtureFlakeHubNew = "https://api.flakehub.com/f/pinned/example/project/1.1.0/0197059a-e45f-7446-86b5-411ccc894ab0/source.tar.gz"
	fixtureHashOld     = "sha256-NeCCThCEP3eCl2l/+27kNNK7QrwZB1IJCrXfrbv5oqU="
	fixtureHashNew     = "sha256-DNBZmuk1YRM2PmwbHzVdXumRjCUzQkMarg4iI/37rOQ="
)

func archiveFixture(t *testing.T, url, rev, narHash string) pin {
	t.Helper()
	var src lockedSource
	raw := fmt.Appendf(nil, `{"type":"tarball","url":%q,"rev":%q,"narHash":%q}`, url, rev, narHash)
	if err := json.Unmarshal(raw, &src); err != nil {
		t.Fatal(err)
	}
	return src.normalize()
}

func TestTarballChangesRequireExactApproval(t *testing.T) {
	const forge = "https://git.clan.lol/clan/clan-core/archive/"
	const release = "https://releases.nixos.org/nixos/unstable/nixos-27.05pre1137158.aaaaaaaaaaaa/nixexprs.tar.xz"
	const mutable = "https://channels.nixos.org/nixos-unstable/nixexprs.tar.xz"
	for _, tc := range []struct {
		name, oldURL, newURL, oldRev, newRev, oldHash, newHash, reason string
	}{
		{"flakehub-url-rollback-at-same-revision", fixtureFlakeHubNew, fixtureFlakeHubOld, revB, revB, fixtureHashNew, fixtureHashNew, "same Git revision"},
		{"digest-changed-at-same-revision", fixtureFlakeHubNew, fixtureFlakeHubNew, revB, revB, fixtureHashOld, fixtureHashNew, "same Git revision"},
		{"digest-changed-without-revisions", forge + revA + ".tar.gz", forge + revA + ".tar.gz", "", "", fixtureHashOld, fixtureHashNew, "without a Git revision"},
		{"channel-alias-claims-newer-revision", release, mutable, revA, revB, fixtureHashOld, fixtureHashNew, "candidate mutable channel URL"},
		{"channel-alias-lacks-a-verifiable-base", mutable, release, revB, revA, fixtureHashOld, fixtureHashNew, "base mutable channel URL"},
		{"flakehub-alias-claims-newer-revision", fixtureFlakeHubOld, "https://flakehub.com/f/example/project/1.tar.gz", revA, revB, fixtureHashOld, fixtureHashNew, "candidate mutable FlakeHub URL"},
		{"forgejo-archive-claims-newer-revision", forge + revA + ".tar.gz", forge + revA + ".tar.gz", revA, revB, fixtureHashOld, fixtureHashNew, "does not match the locked revision"},
		{"release-archive-claims-newer-revision", release, release, revA, revB, fixtureHashOld, fixtureHashNew, "does not match the locked revision"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			old := archiveFixture(t, tc.oldURL, tc.oldRev, tc.oldHash)
			next := archiveFixture(t, tc.newURL, tc.newRev, tc.newHash)
			if old.problem != "" || next.problem != "" || !strings.Contains(old.contentChange(next), tc.reason) {
				t.Fatalf("want approvable archive issue %q, got %q with pin problems %q and %q", tc.reason, old.contentChange(next), old.problem, next.problem)
			}
			if old.tuple() == next.tuple() || strings.Contains(next.tuple(), tc.newURL) || strings.Contains(next.tuple(), tc.newHash) {
				t.Fatalf("archive change did not yield a distinct, redacted exception tuple: %s -> %s", old.tuple(), next.tuple())
			}
		})
	}
}

func TestForgejoArchiveRequiresFullRevisionInURL(t *testing.T) {
	pin := archiveFixture(t, "https://git.clan.lol/clan/clan-core/archive/"+revA[:12]+".tar.gz", revA, fixtureHashOld)
	if pin.public {
		t.Fatal("a short object name must not establish a publicly verifiable archive")
	}
}
