package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const forgejoFixture = `{
  "schema_version": "1.2.1",
  "result": {
    "name": "forgejo",
    "releases": [
      {"name": "17.0", "releaseDate": "2026-10-15", "isLts": false, "isEol": false,
       "eolFrom": "2027-01-28", "isMaintained": true,
       "latest": {"name": "17.0.4", "date": "2026-12-17", "link": "x"}},
      {"name": "15.0", "releaseDate": "2026-04-16", "isLts": true, "isEol": false,
       "eolFrom": "2027-07-15", "isMaintained": true, "latest": {"name": "15.0.14"}},
      {"name": "14.0", "releaseDate": "2026-01-15", "isLts": false, "isEol": true,
       "eolFrom": "2026-04-30", "isMaintained": false, "latest": null}
    ]
  }
}`

const longhornFixture = `{
  "schema_version": "1.2.1",
  "result": {
    "name": "longhorn",
    "releases": [
      {"name": "1.13", "releaseDate": null, "isLts": false, "isEol": false,
       "eolFrom": null, "isMaintained": true, "latest": {"name": "1.13.1"}}
    ]
  }
}`

func server(t *testing.T, routes map[string]string, status map[string]int) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		slug := strings.TrimPrefix(r.URL.Path, "/api/v1/products/")
		if code, ok := status[slug]; ok {
			w.WriteHeader(code)
			return
		}
		body, ok := routes[slug]
		if !ok {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(body))
	}))
	t.Cleanup(srv.Close)
	return srv
}

var fixedNow = time.Date(2026, 12, 24, 23, 59, 0, 0, time.UTC)

func runTo(t *testing.T, srv *httptest.Server, out string, args ...string) (string, error) {
	t.Helper()
	var stderr bytes.Buffer
	full := append([]string{"-api", srv.URL + "/api/v1", "-o", out}, args...)
	err := run(full, &stderr, srv.Client(), fixedNow)
	return stderr.String(), err
}

func TestWritesEveryRelease(t *testing.T) {
	srv := server(t, map[string]string{"forgejo": forgejoFixture, "longhorn": longhornFixture}, nil)
	out := filepath.Join(t.TempDir(), "dates.json")
	if msg, err := runTo(t, srv, out, "longhorn", "forgejo"); err != nil {
		t.Fatal(err, msg)
	}
	raw, err := os.ReadFile(out)
	if err != nil {
		t.Fatal(err)
	}
	var d Dates
	if err := json.Unmarshal(raw, &d); err != nil {
		t.Fatalf("not JSON: %v\n%s", err, raw)
	}
	if d.Fetched != "2026-12-24" || d.Source != srv.URL+"/api/v1/products" {
		t.Fatalf("header = %q %q", d.Fetched, d.Source)
	}
	fj := d.Products["forgejo"]
	if len(fj) != 3 {
		t.Fatalf("forgejo releases = %d, want 3", len(fj))
	}
	if r := fj["17.0"]; *r.EOL != "2027-01-28" || r.IsEOL || r.LTS || *r.Latest != "17.0.4" || *r.Released != "2026-10-15" {
		t.Fatalf("17.0 = %+v", r)
	}
	if r := fj["15.0"]; !r.LTS {
		t.Fatal("15.0 lost its LTS flag")
	}
	if r := fj["14.0"]; !r.IsEOL || r.Latest != nil {
		t.Fatalf("14.0 = %+v", r)
	}
	if r := d.Products["longhorn"]["1.13"]; r.EOL != nil || r.Released != nil {
		t.Fatalf("an unannounced date must stay null: %+v", r)
	}
	// Sorted, one release per line: stable output for diffs.
	want := `{
  "source": "` + srv.URL + `/api/v1/products",
  "fetched": "2026-12-24",
  "products": {
    "forgejo": {
      "14.0": {"eol":"2026-04-30","isEol":true,"lts":false,"latest":null,"released":"2026-01-15"},
      "15.0": {"eol":"2027-07-15","isEol":false,"lts":true,"latest":"15.0.14","released":"2026-04-16"},
      "17.0": {"eol":"2027-01-28","isEol":false,"lts":false,"latest":"17.0.4","released":"2026-10-15"}
    },
    "longhorn": {
      "1.13": {"eol":null,"isEol":false,"lts":false,"latest":"1.13.1","released":null}
    }
  }
}
`
	if string(raw) != want {
		t.Fatalf("file =\n%s\nwant\n%s", raw, want)
	}
	// The same input gives the same bytes.
	if _, err := runTo(t, srv, out, "forgejo", "longhorn"); err != nil {
		t.Fatal(err)
	}
	again, _ := os.ReadFile(out)
	if !bytes.Equal(raw, again) {
		t.Fatal("output depends on argument order")
	}
}

func TestTodayFlag(t *testing.T) {
	srv := server(t, map[string]string{"longhorn": longhornFixture}, nil)
	out := filepath.Join(t.TempDir(), "dates.json")
	if _, err := runTo(t, srv, out, "-today", "2000-01-01", "longhorn"); err != nil {
		t.Fatal(err)
	}
	raw, _ := os.ReadFile(out)
	if !strings.Contains(string(raw), `"fetched": "2000-01-01"`) {
		t.Fatalf("fetched not taken from -today:\n%s", raw)
	}
	if _, err := runTo(t, srv, out, "-today", "yesterday", "longhorn"); err == nil {
		t.Fatal("a bad -today was accepted")
	}
}

// Every failure leaves the existing file as it was.
func TestFailuresWriteNothing(t *testing.T) {
	bad := func(name, body string) map[string]string {
		return map[string]string{"forgejo": forgejoFixture, name: body}
	}
	for _, tc := range []struct {
		name   string
		routes map[string]string
		status map[string]int
		slugs  []string
		want   string
	}{
		{"unknown slug", bad("x", "{}"), nil, []string{"forgejo", "nope"}, "not a product on endoflife.date"},
		{"server error", map[string]string{"forgejo": forgejoFixture}, map[string]int{"longhorn": 500}, []string{"forgejo", "longhorn"}, "500"},
		{"not JSON", bad("longhorn", "<html>"), nil, []string{"forgejo", "longhorn"}, "not JSON"},
		{"schema 2", bad("longhorn", strings.Replace(longhornFixture, `"1.2.1"`, `"2.0.0"`, 1)), nil, []string{"forgejo", "longhorn"}, "schema_version"},
		{"other product", bad("longhorn", strings.Replace(longhornFixture, `"name": "longhorn"`, `"name": "calico"`, 1)), nil, []string{"forgejo", "longhorn"}, "not for this product"},
		{"no releases", bad("longhorn", `{"schema_version":"1.2.1","result":{"name":"longhorn","releases":[]}}`), nil, []string{"forgejo", "longhorn"}, "no releases"},
		{"no isEol", bad("longhorn", strings.Replace(longhornFixture, `"isEol": false,`, ``, 1)), nil, []string{"forgejo", "longhorn"}, "no isEol"},
		{"bad date", bad("longhorn", strings.Replace(longhornFixture, `"eolFrom": null`, `"eolFrom": "soon"`, 1)), nil, []string{"forgejo", "longhorn"}, "not a date"},
		{"duplicate release", bad("longhorn", strings.Replace(longhornFixture, `]`, `,{"name":"1.13","isEol":false}]`, 1)), nil, []string{"forgejo", "longhorn"}, "twice"},
		{"duplicate slug", map[string]string{"forgejo": forgejoFixture}, nil, []string{"forgejo", "forgejo"}, "given twice"},
		{"bad slug", map[string]string{"forgejo": forgejoFixture}, nil, []string{"forgejo", "../etc"}, "not a product slug"},
		{"no slugs", map[string]string{"forgejo": forgejoFixture}, nil, nil, "no product slugs"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			srv := server(t, tc.routes, tc.status)
			dir := t.TempDir()
			out := filepath.Join(dir, "dates.json")
			if err := os.WriteFile(out, []byte("previous\n"), 0o644); err != nil {
				t.Fatal(err)
			}
			_, err := runTo(t, srv, out, tc.slugs...)
			if err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("err = %v, want it to contain %q", err, tc.want)
			}
			raw, _ := os.ReadFile(out)
			if string(raw) != "previous\n" {
				t.Fatalf("the file changed on failure: %q", raw)
			}
			entries, _ := os.ReadDir(dir)
			if len(entries) != 1 {
				t.Fatalf("left files behind: %v", entries)
			}
		})
	}
}
