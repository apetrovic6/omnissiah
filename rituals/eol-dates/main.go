// eol-dates fetches end-of-life dates from the endoflife.date API (v1) for
// the products HOM-191 tracks and writes them to a committed JSON file, from
// which the VictoriaMetrics end-of-life rules are generated. It runs by hand
// (`nix run .#eol-dates`); nothing in the cluster fetches anything.
// docs/manual.md "End-of-life tracking (HOM-191)".
//
//	eol-dates [-api URL] [-o FILE] [-today YYYY-MM-DD] slug...
//
// Every release of every product is kept, so a version bump within the
// fetched releases needs no new fetch. Any error (HTTP status, unknown slug,
// unexpected schema) fails the whole run and leaves the file untouched; the
// file is replaced by rename, never written in place.
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
)

const defaultAPI = "https://endoflife.date/api/v1"

// The schema major this was written against.
const schemaMajor = "1."

// Release is one release cycle as stored in the dates file.
type Release struct {
	// EOL is the end-of-life date (YYYY-MM-DD), or nil when none is announced.
	EOL *string `json:"eol"`
	// IsEOL is endoflife.date's own verdict as of the fetch.
	IsEOL bool `json:"isEol"`
	LTS   bool `json:"lts"`
	// Latest is the newest release in the cycle, when the API knows it.
	Latest   *string `json:"latest"`
	Released *string `json:"released"`
}

// Dates is the whole dates file.
type Dates struct {
	Source   string                        `json:"source"`
	Fetched  string                        `json:"fetched"`
	Products map[string]map[string]Release `json:"products"`
}

type apiProduct struct {
	SchemaVersion string `json:"schema_version"`
	Result        *struct {
		Name     string `json:"name"`
		Releases []struct {
			Name        string  `json:"name"`
			ReleaseDate *string `json:"releaseDate"`
			IsLts       bool    `json:"isLts"`
			IsEol       *bool   `json:"isEol"`
			EolFrom     *string `json:"eolFrom"`
			Latest      *struct {
				Name string `json:"name"`
			} `json:"latest"`
		} `json:"releases"`
	} `json:"result"`
}

var (
	slugRE = regexp.MustCompile(`^[a-z0-9][a-z0-9.-]*$`)
	dateRE = regexp.MustCompile(`^\d{4}-\d{2}-\d{2}$`)
)

func fetchProduct(ctx context.Context, client *http.Client, api, slug string) (map[string]Release, error) {
	url := strings.TrimRight(api, "/") + "/products/" + slug
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", "eol-dates")
	resp, err := client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", slug, err)
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	if err != nil {
		return nil, fmt.Errorf("%s: reading the response: %w", slug, err)
	}
	if resp.StatusCode == http.StatusNotFound {
		return nil, fmt.Errorf("%s: not a product on endoflife.date (404 from %s)", slug, url)
	}
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("%s: %s from %s", slug, resp.Status, url)
	}
	var p apiProduct
	if err := json.Unmarshal(body, &p); err != nil {
		return nil, fmt.Errorf("%s: not JSON: %w", slug, err)
	}
	if !strings.HasPrefix(p.SchemaVersion, schemaMajor) {
		return nil, fmt.Errorf("%s: schema_version %q, want %s*", slug, p.SchemaVersion, schemaMajor)
	}
	if p.Result == nil || p.Result.Name != slug {
		return nil, fmt.Errorf("%s: the response is not for this product", slug)
	}
	if len(p.Result.Releases) == 0 {
		return nil, fmt.Errorf("%s: no releases", slug)
	}
	releases := make(map[string]Release, len(p.Result.Releases))
	for _, r := range p.Result.Releases {
		if r.Name == "" {
			return nil, fmt.Errorf("%s: a release without a name", slug)
		}
		if _, dup := releases[r.Name]; dup {
			return nil, fmt.Errorf("%s: release %q twice", slug, r.Name)
		}
		if r.IsEol == nil {
			return nil, fmt.Errorf("%s %s: no isEol", slug, r.Name)
		}
		if r.EolFrom != nil && !dateRE.MatchString(*r.EolFrom) {
			return nil, fmt.Errorf("%s %s: eolFrom %q is not a date", slug, r.Name, *r.EolFrom)
		}
		rel := Release{EOL: r.EolFrom, IsEOL: *r.IsEol, LTS: r.IsLts, Released: r.ReleaseDate}
		if r.Latest != nil && r.Latest.Name != "" {
			latest := r.Latest.Name
			rel.Latest = &latest
		}
		releases[r.Name] = rel
	}
	return releases, nil
}

func fetchAll(ctx context.Context, client *http.Client, api string, slugs []string, today string) (*Dates, error) {
	if len(slugs) == 0 {
		return nil, errors.New("no product slugs given")
	}
	d := &Dates{Source: strings.TrimRight(api, "/") + "/products", Fetched: today, Products: map[string]map[string]Release{}}
	for _, slug := range slugs {
		if !slugRE.MatchString(slug) {
			return nil, fmt.Errorf("%q is not a product slug", slug)
		}
		if _, dup := d.Products[slug]; dup {
			return nil, fmt.Errorf("%s given twice", slug)
		}
		releases, err := fetchProduct(ctx, client, api, slug)
		if err != nil {
			return nil, err
		}
		d.Products[slug] = releases
	}
	return d, nil
}

func sortedKeys[V any](m map[string]V) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

// encode writes the file with one release per line, for readable diffs.
func encode(d *Dates) ([]byte, error) {
	var b bytes.Buffer
	str := func(s string) string {
		out, _ := json.Marshal(s)
		return string(out)
	}
	fmt.Fprintf(&b, "{\n  \"source\": %s,\n  \"fetched\": %s,\n  \"products\": {\n", str(d.Source), str(d.Fetched))
	products := sortedKeys(d.Products)
	for i, slug := range products {
		fmt.Fprintf(&b, "    %s: {\n", str(slug))
		releases := sortedKeys(d.Products[slug])
		for j, name := range releases {
			rel, err := json.Marshal(d.Products[slug][name])
			if err != nil {
				return nil, err
			}
			fmt.Fprintf(&b, "      %s: %s%s\n", str(name), rel, comma(j, len(releases)))
		}
		fmt.Fprintf(&b, "    }%s\n", comma(i, len(products)))
	}
	b.WriteString("  }\n}\n")
	// The file must stay plain JSON for builtins.fromJSON.
	var check Dates
	if err := json.Unmarshal(b.Bytes(), &check); err != nil {
		return nil, fmt.Errorf("encoded file does not parse: %w", err)
	}
	return b.Bytes(), nil
}

func comma(i, n int) string {
	if i < n-1 {
		return ","
	}
	return ""
}

// writeAtomic replaces path by renaming a temporary file in its directory.
func writeAtomic(path string, data []byte) error {
	tmp, err := os.CreateTemp(filepath.Dir(path), ".eol-dates-*.json")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	if _, err := tmp.Write(data); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Chmod(0o644); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), path)
}

func run(args []string, stderr io.Writer, client *http.Client, now time.Time) error {
	fs := flag.NewFlagSet("eol-dates", flag.ContinueOnError)
	fs.SetOutput(stderr)
	api := fs.String("api", defaultAPI, "endoflife.date API base URL")
	out := fs.String("o", "modules/cartographa/_eol-dates.json", "the dates file to write")
	today := fs.String("today", now.UTC().Format("2006-01-02"), "the fetch date recorded in the file")
	fs.Usage = func() {
		fmt.Fprintln(stderr, "usage: eol-dates [-api URL] [-o FILE] [-today YYYY-MM-DD] slug...")
		fs.PrintDefaults()
	}
	if err := fs.Parse(args); err != nil {
		return err
	}
	if !dateRE.MatchString(*today) {
		return fmt.Errorf("-today %q is not YYYY-MM-DD", *today)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	d, err := fetchAll(ctx, client, *api, fs.Args(), *today)
	if err != nil {
		return err
	}
	data, err := encode(d)
	if err != nil {
		return err
	}
	if err := writeAtomic(*out, data); err != nil {
		return err
	}
	fmt.Fprintf(stderr, "eol-dates: wrote %d products to %s\n", len(d.Products), *out)
	return nil
}

func main() {
	client := &http.Client{Timeout: 30 * time.Second}
	if err := run(os.Args[1:], os.Stderr, client, time.Now()); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			os.Exit(0)
		}
		fmt.Fprintln(os.Stderr, "eol-dates:", err)
		os.Exit(1)
	}
}
