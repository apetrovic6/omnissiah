package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"net/http"
	"os"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
)

var (
	totalCount9Re = regexp.MustCompile(`\A[0-9]{1,9}\z`)
	totalCount6Re = regexp.MustCompile(`\A[0-9]{1,6}\z`)
)

const (
	globSpecial       = "*?[]{}\\!"
	dispatcherVersion = "0.1.0"
)

type JobRow struct {
	ID      int64
	Handle  string
	OwnerID int64
	RepoID  int64
	Status  string
	RunsOn  []string
	Attempt int64
	TaskID  int64
	// RunID is the run the job belongs to. Forgejo v16.0.0+ lists it on the runners/jobs
	// endpoint (convert.ToActionRunJob); v15.0.12 does not, leaving it 0, and ordering
	// then stays oldest-first with no extra API calls.
	RunID int64
}

type RunnerRow struct {
	ID        int64
	UUID      string
	Name      string
	Ephemeral bool
	OwnerID   int64
	RepoID    int64
}

type TaskRow struct {
	ID         int64
	RunNumber  int64
	HeadSHA    string
	WorkflowID string
}

type Forgejo struct {
	Pool           *Pool
	PatFile        string
	SlotName       string
	BaseURL        string
	Client         *http.Client
	Monotonic      func() float64
	RequestTimeout float64

	pat      string
	deadline *float64
}

func newDirectHTTPClient() *http.Client {
	// Direct connections only: no environment proxy, redirects or URL-valued inputs.
	// Pin HTTP/1.1 without automatic gzip (matching Python's http.client) while keeping
	// standard TLS verification and the system CA pool.
	var protos http.Protocols
	protos.SetHTTP1(true)
	return &http.Client{
		Transport: &http.Transport{
			Proxy:              nil,
			DisableKeepAlives:  true,
			DisableCompression: true,
			Protocols:          &protos,
			TLSNextProto:       make(map[string]func(string, *tls.Conn) http.RoundTripper),
		},
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
}

func trimASCIIWhitespace(b []byte) []byte {
	isWS := func(c byte) bool {
		return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\v' || c == '\f'
	}
	start := 0
	for start < len(b) && isWS(b[start]) {
		start++
	}
	end := len(b)
	for end > start && isWS(b[end-1]) {
		end--
	}
	return b[start:end]
}

func (f *Forgejo) authorization() (string, error) {
	if f.pat == "" {
		if f.PatFile == "" {
			return "", newAPIError(fmt.Sprintf("host forgejo-pat-%s credential is unavailable; check LoadCredential", f.Pool.Forge))
		}
		file, err := os.Open(f.PatFile)
		if err != nil {
			return "", newAPIError(fmt.Sprintf("host forgejo-pat-%s credential is unavailable; check LoadCredential", f.Pool.Forge))
		}
		raw, readErr := io.ReadAll(io.LimitReader(file, 4097))
		_ = file.Close()
		if readErr != nil {
			return "", newAPIError(fmt.Sprintf("host forgejo-pat-%s credential is unavailable; check LoadCredential", f.Pool.Forge))
		}
		pat := trimASCIIWhitespace(raw)
		if !tokenRe.Match(pat) {
			return "", newAPIError(fmt.Sprintf("host forgejo-pat-%s credential is empty or invalid", f.Pool.Forge))
		}
		f.pat = string(pat)
	}
	return "token " + f.pat, nil
}

func (f *Forgejo) monotonicNow() float64 {
	if f.Monotonic != nil {
		return f.Monotonic()
	}
	return defaultMonotonic()
}

func (f *Forgejo) reqTimeout() float64 {
	if f.RequestTimeout > 0 {
		return f.RequestTimeout
	}
	return requestTimeout
}

func (f *Forgejo) httpClient() *http.Client {
	if f.Client == nil {
		f.Client = newDirectHTTPClient()
	}
	return f.Client
}

func (f *Forgejo) baseURL() string {
	if f.BaseURL != "" {
		return f.BaseURL
	}
	return f.Pool.URL
}

func (f *Forgejo) Within(seconds float64, fn func() error) error {
	previous := f.deadline
	var d float64
	if math.IsInf(seconds, 1) {
		d = math.Inf(1)
	} else {
		d = f.monotonicNow() + seconds
	}
	if previous != nil && *previous < d {
		d = *previous
	}
	f.deadline = &d
	defer func() {
		f.deadline = previous
	}()
	return fn()
}

func (f *Forgejo) request(operation, method, path string, accepted []int, payload any, limit int) (any, http.Header, int, error) {
	auth, err := f.authorization()
	if err != nil {
		return nil, nil, 0, err
	}
	var bodyReader io.Reader
	hasPayload := payload != nil
	if hasPayload {
		encoded, err := json.Marshal(payload)
		if err != nil {
			return nil, nil, 0, newAPIError(fmt.Sprintf("Forgejo %s: invalid JSON response", operation))
		}
		bodyReader = bytes.NewReader(encoded)
	}

	timeout := f.reqTimeout()
	if f.deadline != nil && !math.IsInf(*f.deadline, 1) {
		rem := *f.deadline - f.monotonicNow()
		if rem < timeout {
			timeout = rem
		}
		if timeout <= 0 {
			return nil, nil, 0, newAPIError("Forgejo request deadline reached")
		}
	}

	// Context deadline covers connect, TLS handshake, response headers and the full body read,
	// so an arbitrarily slow trickle of response bytes cannot stall the dispatcher.
	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(timeout*float64(time.Second)))
	defer cancel()

	req, err := http.NewRequestWithContext(ctx, method, f.baseURL()+"/api/v1"+path, bodyReader)
	if err != nil {
		return nil, nil, 0, newAPIError(fmt.Sprintf("Forgejo %s: connection failed or timed out", operation))
	}
	req.Header.Set("User-Agent", "forgejo-dispatcher/"+dispatcherVersion)
	req.Header.Set("Accept-Encoding", "identity")
	req.Header.Set("Authorization", auth)
	req.Header.Set("Accept", "application/json")
	if hasPayload {
		req.Header.Set("Content-Type", "application/json")
	}

	resp, err := f.httpClient().Do(req)
	if err != nil {
		return nil, nil, 0, newAPIError(fmt.Sprintf("Forgejo %s: connection failed or timed out", operation))
	}
	defer resp.Body.Close()

	if !slices.Contains(accepted, resp.StatusCode) {
		return nil, nil, 0, newHTTPError(operation, resp.StatusCode)
	}
	if method == "DELETE" {
		return nil, resp.Header, resp.StatusCode, nil
	}

	data, readErr := io.ReadAll(io.LimitReader(resp.Body, int64(limit)+1))
	if readErr != nil {
		return nil, nil, 0, newAPIError(fmt.Sprintf("Forgejo %s: connection failed or timed out", operation))
	}
	if len(data) > limit {
		return nil, nil, 0, newAPIError(fmt.Sprintf("Forgejo %s: oversized response", operation))
	}
	decoded, err := decodeStrictJSON(data)
	if err != nil {
		return nil, nil, 0, newAPIError(fmt.Sprintf("Forgejo %s: invalid JSON response", operation))
	}
	return decoded, resp.Header, resp.StatusCode, nil
}

func (f *Forgejo) Identify(expected *int64) (int64, int64, error) {
	pool := f.Pool
	rawUser, _, _, err := f.request("identity", "GET", "/user", []int{200}, nil, maxResponse)
	if err != nil {
		return 0, 0, err
	}
	userMap, ok := rawUser.(map[string]any)
	if !ok {
		return 0, 0, newAPIError(fmt.Sprintf("Forgejo identity is not the expected %s account; check the PAT", pool.Login))
	}
	login, okLogin := matchesAny(loginNameRe, userMap["login"])
	account, okID := positiveInt(userMap["id"])
	if !okLogin || asciiLower(login) != pool.Login || !okID {
		return 0, 0, newAPIError(fmt.Sprintf("Forgejo identity is not the expected %s account; check the PAT", pool.Login))
	}
	owner := account
	if pool.Kind == "org" {
		rawOrg, _, _, err := f.request("organization identity", "GET", "/orgs/"+pool.Owner, []int{200}, nil, maxResponse)
		if err != nil {
			return 0, 0, err
		}
		orgMap, ok := rawOrg.(map[string]any)
		if !ok {
			return 0, 0, newAPIError(fmt.Sprintf("Forgejo organization identity is not %s", pool.Owner))
		}
		name, okName := matchesAny(loginNameRe, orgMap["name"])
		orgID, okOrgID := positiveInt(orgMap["id"])
		if !okName || asciiLower(name) != pool.Owner || !okOrgID || orgID == account {
			return 0, 0, newAPIError(fmt.Sprintf("Forgejo organization identity is not %s", pool.Owner))
		}
		owner = orgID
	}
	if expected != nil && owner != *expected {
		identity := pool.Login + " account"
		if pool.Kind != "user" {
			identity = pool.Owner + " organization"
		}
		return 0, 0, newAPIError(fmt.Sprintf("Forgejo %s ID changed; reconcile ownership before restarting", identity))
	}
	return owner, account, nil
}

func (f *Forgejo) Jobs(owner int64) ([]JobRow, error) {
	rawRows, _, _, err := f.request("jobs", "GET", f.Pool.JobsPath, []int{200}, nil, maxResponse)
	if err != nil {
		return nil, err
	}
	if rawRows == nil { // Forgejo serializes the empty result as a nil slice.
		return []JobRow{}, nil
	}
	list, ok := rawRows.([]any)
	if !ok {
		return nil, newAPIError("Forgejo jobs: unexpected response")
	}
	rowMaps := make([]map[string]any, len(list))
	for i, item := range list {
		m, ok := item.(map[string]any)
		if !ok {
			return nil, newAPIError("Forgejo jobs: unexpected response")
		}
		rowMaps[i] = m
	}

	jobs := make([]JobRow, 0, len(rowMaps))
	for _, row := range rowMaps {
		repoID, okRepo := positiveInt(row["repo_id"])
		runsOnRaw, okRunsOn := row["runs_on"].([]any)
		ownerID, okOwner := positiveInt(row["owner_id"])
		status, okStatus := row["status"].(string)
		handle, okHandle := handleOKAny(row["handle"])
		id, okID := positiveInt(row["id"])
		attempt, okAttempt := nonnegInt(row["attempt"])
		taskID, okTask := nonnegInt(row["task_id"])
		// run_id is optional: absent on v15.0.12, present on v16.0.0+. Present-but-invalid
		// metadata is refused like every other field.
		runID := int64(0)
		if rawRunID, exists := row["run_id"]; exists {
			parsedRunID, okRunID := nonnegInt(rawRunID)
			if !okRunID {
				return nil, newAPIError("Forgejo jobs: unexpected job metadata")
			}
			runID = parsedRunID
		}
		if !okRepo || !okRunsOn || !okOwner || ownerID != owner ||
			!okStatus || (status != "waiting" && status != "running") ||
			!okHandle || !okID || !okAttempt || !okTask {
			return nil, newAPIError("Forgejo jobs: unexpected job metadata")
		}
		runsOn := make([]string, len(runsOnRaw))
		for i, lblRaw := range runsOnRaw {
			lbl, ok := lblRaw.(string)
			if !ok {
				return nil, newAPIError("Forgejo jobs: unexpected job metadata")
			}
			runsOn[i] = lbl
		}
		if f.Pool.Repos == nil || f.Pool.Repos[repoID] {
			jobs = append(jobs, JobRow{
				ID:      id,
				Handle:  handle,
				OwnerID: ownerID,
				RepoID:  repoID,
				Status:  status,
				RunsOn:  runsOn,
				Attempt: attempt,
				TaskID:  taskID,
				RunID:   runID,
			})
		}
	}
	return jobs, nil
}

// Runners reads all pages before deleting, so our deletes cannot move rows between pages.
func (f *Forgejo) Runners() ([]RunnerRow, error) {
	var rows []RunnerRow
	seen := make(map[int64]bool)
	var expectedTotal *int64

	for page := 1; page <= 100; page++ {
		rawBatch, headers, _, err := f.request(
			"list owned runners",
			"GET",
			fmt.Sprintf("%s?visible=false&page=%d&limit=50", f.Pool.RunnersPath, page),
			[]int{200},
			nil,
			maxResponse,
		)
		if err != nil {
			return nil, err
		}
		totalStr := headers.Get("X-Total-Count")
		batch, ok := rawBatch.([]any)
		if !ok || !totalCount9Re.MatchString(totalStr) {
			return nil, newAPIError("Forgejo list owned runners: invalid inventory or pagination")
		}
		total, err := strconv.ParseInt(totalStr, 10, 64)
		if err != nil {
			return nil, newAPIError("Forgejo list owned runners: invalid inventory or pagination")
		}
		if expectedTotal != nil && total != *expectedTotal {
			return nil, newAPIError("Forgejo list owned runners: inventory changed during pagination")
		}
		expectedTotal = &total

		for _, item := range batch {
			row, ok := item.(map[string]any)
			if !ok {
				return nil, newAPIError("Forgejo list owned runners: invalid row or inventory changed during pagination")
			}
			id, okID := positiveInt(row["id"])
			uuid, okUUID := matchesAny(uuidRe, row["uuid"])
			name, okName := row["name"].(string)
			ephemeral, okEph := row["ephemeral"].(bool)
			ownerID, okOwner := nonnegInt(row["owner_id"])
			repoID, okRepo := nonnegInt(row["repo_id"])
			if !okID || seen[id] || !okUUID || !okName || !okEph || !okOwner || !okRepo {
				return nil, newAPIError("Forgejo list owned runners: invalid row or inventory changed during pagination")
			}
			seen[id] = true
			rows = append(rows, RunnerRow{
				ID:        id,
				UUID:      uuid,
				Name:      name,
				Ephemeral: ephemeral,
				OwnerID:   ownerID,
				RepoID:    repoID,
			})
		}

		// The server supplies Link and X-Total-Count. Never use the URL from Link,
		// even on the same origin: synthesize only the next fixed inventory request.
		nextPage := slices.ContainsFunc(headers.Values("Link"), func(link string) bool {
			return strings.Contains(link, `; rel="next"`)
		})
		if int64(len(rows)) == total && !nextPage {
			return rows, nil
		}
		if len(batch) == 0 || int64(len(rows)) >= total {
			return nil, newAPIError("Forgejo list owned runners: inconsistent pagination; retrying")
		}
	}
	return nil, newAPIError("Forgejo list owned runners: inventory exceeds 100 pages; reconcile manually")
}

func (f *Forgejo) Register(name string) (RunnerID, any, error) {
	rawResult, _, _, err := f.request(
		"register runner",
		"POST",
		f.Pool.RunnersPath,
		[]int{201},
		map[string]any{"name": name, "ephemeral": true},
		maxResponse,
	)
	if err != nil {
		return RunnerID{}, nil, err
	}
	result, ok := rawResult.(map[string]any)
	if !ok {
		return RunnerID{}, nil, newAPIError("Forgejo register runner: invalid registration response")
	}
	runner, ok := parseRunnerID(map[string]any{
		"id":   result["id"],
		"uuid": result["uuid"],
	})
	if !ok {
		return RunnerID{}, nil, newAPIError("Forgejo register runner: invalid ID or UUID; reconciling by name")
	}
	return runner, result["token"], nil
}

// RunnerStatus returns Forgejo's status for this slot's runner, or "" once the runner is gone.
//
// "active" means the runner called UpdateTask or UpdateLog within the last 10 s
// (Forgejo v15.0.12 routers/api/actions/runner/interceptor.go:48-51, models/actions/runner.go:73-111).
// Only a runner that holds a task makes those calls; a busy forgejo-runner sends UpdateLog
// every report interval (1 s by default) even without new rows.
func (f *Forgejo) RunnerStatus(runner RunnerID) (string, error) {
	rawRow, _, _, err := f.request(
		"runner status",
		"GET",
		fmt.Sprintf("%s/%d", f.Pool.RunnersPath, runner.ID),
		[]int{200},
		nil,
		maxResponse,
	)
	if err != nil {
		if httpErr, ok := err.(*HTTPError); ok && httpErr.Status == 404 {
			return "", nil
		}
		return "", err
	}
	row, ok := rawRow.(map[string]any)
	if !ok {
		return "", newAPIError("Forgejo runner status: invalid or mismatched runner")
	}
	id, okID := exactInt(row["id"])
	uuid, okUUID := row["uuid"].(string)
	if !okID || id != runner.ID || !okUUID || uuid != runner.UUID {
		return "", newAPIError("Forgejo runner status: invalid or mismatched runner")
	}
	status, okStatus := row["status"].(string)
	if !okStatus || !slices.Contains(runnerStatuses, status) {
		return "", newAPIError("Forgejo runner status: unknown status")
	}
	return status, nil
}

func (f *Forgejo) Delete(runner RunnerID) error {
	_, _, status, err := f.request(
		"delete runner",
		"DELETE",
		fmt.Sprintf("%s/%d", f.Pool.RunnersPath, runner.ID),
		[]int{204, 404},
		nil,
		maxResponse,
	)
	if err != nil {
		return err
	}
	slot := f.SlotName
	if slot == "" {
		slot = currentSlot.Slot
	}
	logMsg(slot, f.Pool, fmt.Sprintf("runner %d cleanup: HTTP %d", runner.ID, status))
	return nil
}

// The /repos routes need the PAT's read:repository scope (Forgejo v15.0.12 routers/api/v1/api.go:1075-1076).

func (f *Forgejo) Repository(path string, repoID int64, owner int64) (map[string]any, error) {
	rawRepo, _, _, err := f.request("repository", "GET", path, []int{200}, nil, maxResponse)
	if err != nil {
		return nil, err
	}
	repo, ok := rawRepo.(map[string]any)
	if !ok {
		return nil, newAPIError(fmt.Sprintf("Forgejo repository: %s does not match the configured repository ID and owner", path))
	}
	gotID, okID := exactInt(repo["id"])
	meta, okMeta := repo["owner"].(map[string]any)
	var login string
	var okLogin, okMetaID bool
	var metaID int64
	if okMeta {
		login, okLogin = matchesAny(loginNameRe, meta["login"])
		metaID, okMetaID = exactInt(meta["id"])
	}
	if !okID || gotID != repoID || !okMeta || !okLogin || asciiLower(login) != f.Pool.Owner || !okMetaID || metaID != owner {
		return nil, newAPIError(fmt.Sprintf("Forgejo repository: %s does not match the configured repository ID and owner", path))
	}
	if _, ok := repo["mirror"].(bool); !ok {
		return nil, newAPIError("Forgejo repository: unexpected repository metadata")
	}
	return repo, nil
}

// User returns a trust user's account ID (GET /users/{login}, user scope). A renamed account answers 307: not followed.
func (f *Forgejo) User(login string) (int64, error) {
	rawUser, _, _, err := f.request("trust user", "GET", "/users/"+login, []int{200}, nil, maxResponse)
	if err != nil {
		return 0, err
	}
	userMap, ok := rawUser.(map[string]any)
	if !ok {
		return 0, newAPIError("Forgejo trust user: unexpected account metadata")
	}
	name, okName := matchesAny(loginNameRe, userMap["login"])
	id, okID := positiveInt(userMap["id"])
	if !okName || asciiLower(name) != login || !okID {
		return 0, newAPIError("Forgejo trust user: unexpected account metadata")
	}
	return id, nil
}

func (f *Forgejo) forEachAccessRow(operation, path string, visit func(row map[string]any, id int64) (bool, error)) error {
	seen := make(map[int64]bool)
	var total *int64
	for page := 1; page <= 20; page++ {
		rawRows, headers, _, err := f.request(
			operation,
			"GET",
			fmt.Sprintf("%s?page=%d&limit=50", path, page),
			[]int{200},
			nil,
			maxResponse,
		)
		if err != nil {
			return err
		}
		countStr := headers.Get("X-Total-Count")
		rows, ok := rawRows.([]any)
		if !ok || !totalCount6Re.MatchString(countStr) {
			return newAPIError(fmt.Sprintf("Forgejo %s: invalid access list or pagination", operation))
		}
		parsedCount, err := strconv.ParseInt(countStr, 10, 64)
		if err != nil {
			return newAPIError(fmt.Sprintf("Forgejo %s: invalid access list or pagination", operation))
		}
		if total != nil && parsedCount != *total {
			return newAPIError(fmt.Sprintf("Forgejo %s: list changed during pagination", operation))
		}
		total = &parsedCount

		for _, item := range rows {
			row, ok := item.(map[string]any)
			if !ok {
				return newAPIError(fmt.Sprintf("Forgejo %s: invalid or duplicate account", operation))
			}
			id, okID := positiveInt(row["id"])
			if !okID || seen[id] {
				return newAPIError(fmt.Sprintf("Forgejo %s: invalid or duplicate account", operation))
			}
			seen[id] = true
			stop, err := visit(row, id)
			if err != nil || stop {
				return err
			}
		}
		if int64(len(seen)) == *total {
			return nil
		}
		if len(rows) == 0 || int64(len(seen)) > *total {
			return newAPIError(fmt.Sprintf("Forgejo %s: inconsistent pagination", operation))
		}
	}
	return newAPIError(fmt.Sprintf("Forgejo %s: access list exceeds 20 pages", operation))
}

// WriterGap checks actual access: Forgejo hides stale team allowlist entries in branch protections.
func (f *Forgejo) WriterGap(path string, trustIDs map[string]int64) (string, error) {
	loginFor := func(operation string, row map[string]any) (string, error) {
		login, ok := matchesAny(loginNameRe, row["login"])
		if !ok {
			return "", newAPIError(fmt.Sprintf("Forgejo %s: invalid account login", operation))
		}
		return asciiLower(login), nil
	}

	var gap string
	err := f.forEachAccessRow("collaborators", path+"/collaborators", func(row map[string]any, rowID int64) (bool, error) {
		login, err := loginFor("collaborators", row)
		if err != nil {
			return false, err
		}
		rawBody, _, _, err := f.request(
			"collaborator permission",
			"GET",
			fmt.Sprintf("%s/collaborators/%s/permission", path, login),
			[]int{200},
			nil,
			maxResponse,
		)
		if err != nil {
			return false, err
		}
		body, ok := rawBody.(map[string]any)
		if !ok {
			return false, newAPIError("Forgejo collaborator permission: unexpected access mode or account")
		}
		permission, okPerm := body["permission"].(string)
		userMap, okUser := body["user"].(map[string]any)
		if !okPerm || !okUser || !slices.Contains([]string{"none", "read", "write", "admin", "owner"}, permission) {
			return false, newAPIError("Forgejo collaborator permission: unexpected access mode or account")
		}
		userID, okUID := positiveInt(userMap["id"])
		if !okUID || userID != rowID {
			return false, newAPIError("Forgejo collaborator permission: unexpected access mode or account")
		}
		permLogin, err := loginFor("collaborator permission", userMap)
		if err != nil {
			return false, err
		}
		if permLogin != login {
			return false, newAPIError("Forgejo collaborator permission: unexpected access mode or account")
		}
		if (permission == "write" || permission == "admin" || permission == "owner") && trustIDs[login] != rowID {
			gap = "repository has a write or admin collaborator outside trust.users"
			return true, nil
		}
		return false, nil
	})
	if err != nil || gap != "" {
		return gap, err
	}

	if f.Pool.Kind == "org" {
		rawTeams, _, _, err := f.request("repository teams", "GET", path+"/teams", []int{200}, nil, maxResponse)
		if err != nil {
			return "", err
		}
		teams, ok := rawTeams.([]any)
		if !ok || len(teams) == 0 {
			return "", newAPIError("Forgejo repository teams: missing organization teams")
		}
		seenTeams := make(map[int64]bool, len(teams))
		for _, item := range teams {
			teamMap, ok := item.(map[string]any)
			if !ok {
				return "", newAPIError("Forgejo repository teams: invalid or duplicate team")
			}
			teamID, okID := positiveInt(teamMap["id"])
			if !okID || seenTeams[teamID] {
				return "", newAPIError("Forgejo repository teams: invalid or duplicate team")
			}
			seenTeams[teamID] = true
			err := f.forEachAccessRow("team members", fmt.Sprintf("/teams/%d/members", teamID), func(row map[string]any, rowID int64) (bool, error) {
				memberLogin, err := loginFor("team members", row)
				if err != nil {
					return false, err
				}
				if trustIDs[memberLogin] != rowID {
					gap = "repository team has a member outside trust.users"
					return true, nil
				}
				return false, nil
			})
			if err != nil || gap != "" {
				return gap, err
			}
		}
	}
	return "", nil
}

// BranchProtections returns all branch protection rules (GET /repos/{o}/{r}/branch_protections: one unpaginated list).
//
// The route needs read:repository and repository admin access (routers/api/v1/api.go:864-872).
func (f *Forgejo) BranchProtections(path string) ([]map[string]any, error) {
	rawRules, _, _, err := f.request("branch protections", "GET", path+"/branch_protections", []int{200}, nil, maxResponse)
	if err != nil {
		return nil, err
	}
	if rawRules == nil { // Forgejo serializes the empty result as a nil slice.
		return []map[string]any{}, nil
	}
	list, ok := rawRules.([]any)
	if !ok {
		return nil, newAPIError("Forgejo branch protections: unexpected response")
	}
	out := make([]map[string]any, len(list))
	for i, item := range list {
		m, ok := item.(map[string]any)
		if !ok {
			return nil, newAPIError("Forgejo branch protections: unexpected response")
		}
		out[i] = m
	}
	return out, nil
}

// Task returns the task a runner created for a job. Tasks are listed newest first (`id` DESC).
func (f *Forgejo) Task(path string, taskID int64) (TaskRow, error) {
	for page := 1; page <= taskPages; page++ {
		rawBody, _, _, err := f.request(
			"tasks",
			"GET",
			fmt.Sprintf("%s/actions/tasks?status=running&page=%d&limit=50", path, page),
			[]int{200},
			nil,
			maxResponse,
		)
		if err != nil {
			return TaskRow{}, err
		}
		body, ok := rawBody.(map[string]any)
		if !ok {
			return TaskRow{}, newAPIError("Forgejo tasks: unexpected response")
		}
		runs, ok := body["workflow_runs"].([]any)
		if !ok {
			return TaskRow{}, newAPIError("Forgejo tasks: unexpected response")
		}
		sawOlder := false
		for _, item := range runs {
			row, ok := item.(map[string]any)
			if !ok {
				return TaskRow{}, newAPIError("Forgejo tasks: unexpected task metadata")
			}
			id, okID := positiveInt(row["id"])
			if !okID {
				return TaskRow{}, newAPIError("Forgejo tasks: unexpected task metadata")
			}
			if id == taskID {
				runNum, okRN := positiveInt(row["run_number"])
				headSHA, okSHA := row["head_sha"].(string)
				wfID, okWF := row["workflow_id"].(string)
				if !okRN || !okSHA || !okWF {
					return TaskRow{}, newAPIError("Forgejo tasks: unexpected task metadata")
				}
				return TaskRow{
					ID:         id,
					RunNumber:  runNum,
					HeadSHA:    headSHA,
					WorkflowID: wfID,
				}, nil
			}
			if id < taskID {
				sawOlder = true
			}
		}
		if len(runs) == 0 || sawOlder {
			break
		}
	}
	return TaskRow{}, newAPIError("Forgejo tasks: the job's task is not listed")
}

// DeployKeysReadOnly returns true only if every deploy key on the repository is read-only (GET /repos/{o}/{r}/keys, all pages).
//
// Forgejo attributes a deploy-key push to the repository owner (routers/private/serv.go:266-270), so a
// write deploy key could impersonate a trusted user. The route needs read:repository and repository admin access.
func (f *Forgejo) DeployKeysReadOnly(path string) (bool, error) {
	seen := make(map[int64]bool)
	var total *int64
	for page := 1; page <= 20; page++ {
		rawRows, headers, _, err := f.request(
			"deploy keys",
			"GET",
			fmt.Sprintf("%s/keys?page=%d&limit=50", path, page),
			[]int{200},
			nil,
			maxResponse,
		)
		if err != nil {
			return false, err
		}
		countStr := headers.Get("X-Total-Count")
		rows, ok := rawRows.([]any)
		if !ok || !totalCount6Re.MatchString(countStr) {
			return false, newAPIError("Forgejo deploy keys: invalid list or pagination")
		}
		parsedCount, err := strconv.ParseInt(countStr, 10, 64)
		if err != nil {
			return false, newAPIError("Forgejo deploy keys: invalid list or pagination")
		}
		if total != nil && parsedCount != *total {
			return false, newAPIError("Forgejo deploy keys: list changed during pagination")
		}
		total = &parsedCount

		for _, item := range rows {
			row, ok := item.(map[string]any)
			if !ok {
				return false, newAPIError("Forgejo deploy keys: unexpected key metadata")
			}
			id, okID := positiveInt(row["id"])
			if !okID || seen[id] {
				return false, newAPIError("Forgejo deploy keys: unexpected key metadata")
			}
			seen[id] = true
			ro, okRO := row["read_only"].(bool)
			if !okRO || !ro {
				return false, nil
			}
		}
		if int64(len(seen)) == *total {
			return true, nil
		}
		if len(rows) == 0 {
			return false, newAPIError("Forgejo deploy keys: inconsistent pagination")
		}
	}
	return false, newAPIError("Forgejo deploy keys: too many keys to check")
}

// RunByNumber returns the run whose per-repository index is `number`: unique per repository.
func (f *Forgejo) RunByNumber(path string, number int64) (map[string]any, error) {
	rawBody, _, _, err := f.request(
		"runs",
		"GET",
		fmt.Sprintf("%s/actions/runs?run_number=%d&limit=50", path, number),
		[]int{200},
		nil,
		maxRunResponse,
	)
	if err != nil {
		return nil, err
	}
	body, ok := rawBody.(map[string]any)
	if !ok {
		return nil, newAPIError("Forgejo runs: no single run for the task's run number")
	}
	tc, okTC := exactInt(body["total_count"])
	runs, okRuns := body["workflow_runs"].([]any)
	if !okTC || tc != 1 || !okRuns || len(runs) != 1 {
		return nil, newAPIError("Forgejo runs: no single run for the task's run number")
	}
	run, okRun := runs[0].(map[string]any)
	if !okRun {
		return nil, newAPIError("Forgejo runs: no single run for the task's run number")
	}
	idx, okIdx := exactInt(run["index_in_repo"])
	_, okID := positiveInt(run["id"])
	if !okIdx || idx != number || !okID {
		return nil, newAPIError("Forgejo runs: no single run for the task's run number")
	}
	return run, nil
}

// RunByID returns one run by its database id (GET /repos/{o}/{r}/actions/runs/{id}, GetActionRun).
//
// The single-run response has the same server-set fields as the runs listing (convert.ToActionRun):
// event, trigger_event, prettyref, event_payload and repository.default_branch. The server answers 404
// when the id belongs to another repository, so a wrong path can never leak another repo's run.
func (f *Forgejo) RunByID(path string, runID int64) (map[string]any, error) {
	rawBody, _, _, err := f.request(
		"runs",
		"GET",
		fmt.Sprintf("%s/actions/runs/%d", path, runID),
		[]int{200},
		nil,
		maxRunResponse,
	)
	if err != nil {
		return nil, err
	}
	run, ok := rawBody.(map[string]any)
	if !ok {
		return nil, newAPIError("Forgejo runs: unexpected run response")
	}
	id, okID := positiveInt(run["id"])
	if !okID || id != runID {
		return nil, newAPIError("Forgejo runs: response is not the requested run")
	}
	return run, nil
}

// PullRequest returns one pull request by its index (GET /repos/{o}/{r}/pulls/{n}). The server-set
// fields used by the live pre-delivery re-read are state, user (poster), flow and head.sha / head.repo_id
// / base.repo_id. The server answers 404 for a missing or foreign index. read:repository covers it.
func (f *Forgejo) PullRequest(path string, number int64) (map[string]any, error) {
	rawBody, _, _, err := f.request(
		"pull request",
		"GET",
		fmt.Sprintf("%s/pulls/%d", path, number),
		[]int{200},
		nil,
		maxResponse,
	)
	if err != nil {
		return nil, err
	}
	pr, ok := rawBody.(map[string]any)
	if !ok {
		return nil, newAPIError("Forgejo pull request: unexpected metadata")
	}
	index, okIndex := exactInt(pr["number"])
	if !okIndex || index != number {
		return nil, newAPIError("Forgejo pull request: response is not the requested pull request")
	}
	return pr, nil
}

// trustedRun returns "" when the run is trusted, else a fixed reason. Fields are server-set; nothing the job controls.
//
// trustIDs maps configured logins to account IDs pinned at startup.
//
// Forgejo v15.0.12 semantics:
//   - is_fork_pull_request is true for fork PRs AND for every AGit PR (models/issues/pull.go:473-488). Re-runs
//     keep it, and keep event and trigger_user (services/actions/rerun.go:56-122). So a fork PR re-run by manjo
//     stays untrusted.
//   - approved_by only records who let a fork run start (services/actions/run.go:43-60). It never grants trust.
//   - trigger_user is the event's doer (services/actions/notifier_helper.go:377), the dispatcher for
//     workflow_dispatch (services/actions/workflows.go:146-152), and the forgejo-actions user (-2) for
//     schedules, which always run the default branch (notifier_helper.go:610-623, schedule_tasks.go:134-143).
//     "manjo" therefore means any holder of a manjo write credential, agents with a manjo token included. Forgejo
//     also attributes deploy-key pushes to the repository owner (routers/private/serv.go:266-270), which is why
//     resolve refuses trust while the repository has any write deploy key.
//   - Only the default branch is trusted. prettyref is the run's ref short name (models/actions/run.go:134-140): a
//     branch or tag push and a dispatch on a branch or tag resolve to refs/heads|tags/<name> and show <name>, but a
//     dispatch accepts any ref git resolves (routers/api/v1/repo/action.go DispatchWorkflow, modules/git/
//     repo_ref.go:69-82). "pull/5/head" or a commit SHA stays verbatim and never equals the default branch name.
//     A tag named exactly like the default branch shows the same prettyref, and any writer can create one, so
//     push and dispatch also need event_payload.ref == refs/heads/<default> (onDefaultBranchRef).
//   - Any default-branch push, by anyone, re-creates the repository's schedules with the forgejo-actions user as
//     trigger (notifier_helper.go:542-627). A schedule therefore says nothing about who wrote it, so schedule
//     trust is a per-repository opt-in (trust.repos.<id>.schedules) and relies on protectionGap.
func trustedRun(run map[string]any, repoID int64, owner int64, pool *Pool, trustIDs map[string]int64) string {
	repository, okRepo := run["repository"].(map[string]any)
	userMap, okUser := run["trigger_user"].(map[string]any)
	if !okRepo || !okUser {
		return "invalid run metadata"
	}
	repoOwner, okOwner := repository["owner"].(map[string]any)
	if !okOwner {
		return "invalid run metadata"
	}

	gotRepoID, okRepoID := positiveInt(repository["id"])
	repoOwnerLogin, okOwnerLogin := repoOwner["login"].(string)
	gotOwnerID, okOwnerID := exactInt(repoOwner["id"])
	gotUserID, okUserID := exactInt(userMap["id"])
	isForkPR, okFork := run["is_fork_pull_request"].(bool)
	needApproval, okApproval := run["need_approval"].(bool)
	event, hasEvent := run["event"].(string)
	triggerEvent, hasTriggerEvent := run["trigger_event"].(string)
	schedule, okSchedule := exactInt(run["ScheduleID"])
	prettyref, okPretty := run["prettyref"].(string)
	defaultBranch, okBranch := repository["default_branch"].(string)

	// Ensure keys actually existed as strings (not nil missing keys).
	_, existsEvent := run["event"]
	_, existsTrigger := run["trigger_event"]
	_, existsSchedule := run["ScheduleID"]
	_, existsFork := run["is_fork_pull_request"]
	_, existsApproval := run["need_approval"]
	_, existsPretty := run["prettyref"]

	if !existsEvent || !existsTrigger || !existsSchedule || !existsFork || !existsApproval || !existsPretty ||
		!okRepoID || !okOwnerLogin || !okOwnerID || !okUserID || !okFork || !okApproval ||
		!hasEvent || !hasTriggerEvent || !okSchedule || !okPretty || !okBranch ||
		defaultBranch == "" || prettyref == "" {
		return "invalid run metadata"
	}

	if gotRepoID != repoID || gotOwnerID != owner || !matches(loginNameRe, repoOwnerLogin) || asciiLower(repoOwnerLogin) != pool.Owner {
		return "repository mismatch"
	}
	onDefault := prettyref == defaultBranch
	var pinned *int64
	if loginStr, ok := matchesAny(loginNameRe, userMap["login"]); ok {
		if p, found := trustIDs[asciiLower(loginStr)]; found {
			pinned = &p
		}
	}
	denied := ""
	if pinned == nil {
		denied = "not in the trust allowlist"
	} else if gotUserID != *pinned {
		denied = "ID differs from the pinned trust user; reconcile the account before trusting it"
	}

	// Owner same-repo pull requests (branch flow AND AGit) qualify where the repository opts in. This
	// branch runs BEFORE the fork rejection: Forgejo marks every AGit PR is_fork_pull_request=true
	// (models/issues/pull.go:473-488), so that flag cannot distinguish an owner AGit PR from a fork.
	// The poster, sender and trigger user must all be the pinned trust user, and the payload must bind
	// the run to a same-repo PR head on the default branch (see ownPullRequestRun).
	if event == "pull_request" && triggerEvent == "pull_request" {
		return ownPullRequestRun(run, repoID, pool, trustIDs, denied, gotUserID, needApproval, schedule, defaultBranch, isForkPR)
	}
	if isForkPR {
		return "fork or AGit pull request"
	}
	if needApproval {
		return "awaiting approval"
	}

	if event == "push" && triggerEvent == "push" {
		if schedule != 0 {
			return "push run carries a schedule"
		}
		if denied != "" {
			return "push user " + denied
		}
		if !onDefault {
			return "push not on the default branch"
		}
		if !onDefaultBranchRef(run, defaultBranch) {
			return "push ref is not the default branch"
		}
		return ""
	}
	if triggerEvent == "schedule" && (event == "push" || event == "schedule") {
		if schedule <= 0 {
			return "schedule run without a schedule"
		}
		if gotUserID != actionsUser {
			return "schedule not triggered by forgejo-actions"
		}
		if !onDefault {
			return "schedule not on the default branch"
		}
		if pool.TrustRepos[repoID].Schedules {
			return ""
		}
		return "schedule trust not enabled for this repository"
	}
	// A dispatch run stores Event = TriggerEvent = workflow_dispatch (services/actions/workflows.go:150-152), but the
	// API serialises Event through HookEventType.Event() (services/convert/action.go:38), which has no case for
	// workflow_dispatch and returns "" (modules/webhook/type.go). Every real dispatch therefore arrives as
	// event "" with trigger_event "workflow_dispatch" (seen live 2026-11-29, omnissiah run #37). trigger_event is
	// server-set, and only DispatchWorkflow writes "workflow_dispatch" there; "workflow_dispatch" in event is kept
	// for a Forgejo that fixes the conversion.
	if (event == "workflow_dispatch" || event == "") && triggerEvent == "workflow_dispatch" {
		if denied != "" {
			return "dispatch user " + denied
		}
		// Any ref git resolves is accepted: refs/pull/N/head ("#N"), "pull/5/head", a SHA, another branch or a tag.
		if !onDefault {
			return "dispatch not on the default branch"
		}
		if !onDefaultBranchRef(run, defaultBranch) {
			return "dispatch ref is not the default branch"
		}
		return ""
	}
	return "event is not push, schedule or workflow_dispatch"
}

// onDefaultBranchRef reports whether a push or dispatch run's full ref is refs/heads/<default branch>.
//
// prettyref is only the short name, so a tag named like the default branch looks identical, and a dispatch on
// "master" resolves to refs/tags/master when that tag exists: Forgejo's ExpandRef checks tags before branches
// (modules/git/repo_ref.go:69-82, services/actions/workflows.go GetWorkflowFromCommit). Any writer can create
// such a tag. The API has no raw ref field, but the server-set event_payload carries it:
// the push payload's ref (refs/heads|tags/<name>) and the dispatch payload's ref, the expanded ref the run
// used (services/actions/workflows.go Dispatch). Schedules don't need it: they come only from
// refs/heads/<default branch> pushes (services/actions/notifier_helper.go handleSchedules).
func onDefaultBranchRef(run map[string]any, defaultBranch string) bool {
	raw, ok := run["event_payload"].(string)
	if !ok {
		return false
	}
	var payload map[string]any
	if err := json.Unmarshal([]byte(raw), &payload); err != nil {
		return false
	}
	ref, ok := payload["ref"].(string)
	return ok && ref == "refs/heads/"+defaultBranch
}

// isPullRequestRun reports whether a run is a pull_request run (the owner-PR trust branch). Used to
// choose the per-run sccache delivery (read-only for PRs, never the RW key) and the live PR re-read.
func isPullRequestRun(run map[string]any) bool {
	event, _ := run["event"].(string)
	triggerEvent, _ := run["trigger_event"].(string)
	return event == "pull_request" && triggerEvent == "pull_request"
}

// trustUserDenial returns "" when userMap is a pinned trust user whose account ID matches the pin,
// else a fixed reason. Mirrors the trigger-user check in trustedRun (login allowlist + ID pin).
func trustUserDenial(userMap map[string]any, trustIDs map[string]int64) string {
	loginStr, ok := matchesAny(loginNameRe, userMap["login"])
	if !ok {
		return "not in the trust allowlist"
	}
	p, found := trustIDs[asciiLower(loginStr)]
	if !found {
		return "not in the trust allowlist"
	}
	id, ok := exactInt(userMap["id"])
	if !ok || id != p {
		return "ID differs from the pinned trust user; reconcile the account before trusting it"
	}
	return ""
}

// ownPullRequestRun returns "" when a pull_request run is the owner's own same-repo PR (branch flow
// or AGit), else a fixed reason. Every field is server-set; nothing the job controls.
//
// Forgejo v17 semantics (verified against the v17.0.3 tag; noosphere runs 17.0.3, cerberus 15.0.13 until its upgrade):
//   - is_fork_pull_request is true for forks AND every AGit PR (models/issues/pull.go IsForkPullRequest),
//     so it is used only for the flow-consistency cross-check, never as a rejection here.
//   - The runs API has no poster field; the poster is event_payload.pull_request.user (services/convert/
//     action.go ToActionRun omits pull_request_poster_id). trigger_user and payload.sender are the event
//     doer (notifier_helper.go): on synchronized the doer is the pusher of the new head; on opened the
//     doer is the PR creator (poster) — for a branch-flow PR opened via the UI/API that is NOT necessarily
//     the account that pushed the head branch earlier, so opened is trusted on the poster pin plus the
//     write-access guarantee for the head branch, not on "doer == head pusher".
//   - Only opened/synchronized qualify: on reopened/labelled/closed/edited the doer is whoever clicked,
//     not the pusher of the head (live ci-closed.yaml runs are 'closed' on a merge SHA).
//   - In v17 an AGit PR head refs/pull/<N>/head is DIRECTLY pushable (services/agit/agit.go IsPull(),
//     routers/private/hook_pre_receive.go preReceivePull), including force push, by anyone with code
//     write OR the PR poster. The v15 <login>/<topic> branch prefix is therefore NOT the guarantee.
//     The load-bearing guarantees are: the trigger_user/sender pin (the doer must be the pinned owner),
//     WriterGap (no writer outside trust.users, so only the owner has code write), the poster pin (only
//     the owner can be poster of a trusted PR, and only poster-or-writer can push its head), and
//     head.sha == commit_sha plus the live pre-delivery re-read. A branch-flow head push needs write.
//   - head.repo_id == base.repo_id == repoID rejects forks (a deleted fork leaves head.repo null /
//     repo_id -1, services/convert/pull.go). base.ref must be the default branch.
//   - head.sha == commit_sha and prettyref == "#<number>" bind the payload to this exact run; head.ref is
//     refs/pull/<number>/head for AGit (flow 1) and the branch name for branch flow (flow 0).
//
// A live re-read of the PR before delivery (Queue.verifyPullRequestLive) guards the parsed snapshot.
func ownPullRequestRun(run map[string]any, repoID int64, pool *Pool, trustIDs map[string]int64, denied string, gotUserID int64, needApproval bool, schedule int64, defaultBranch string, isForkPR bool) string {
	if !pool.TrustRepos[repoID].PullRequests {
		return "pull request trust not enabled for this repository"
	}
	if needApproval {
		return "awaiting approval"
	}
	if approvedBy, ok := exactInt(run["approved_by"]); !ok || approvedBy != 0 {
		return "pull request run was approved"
	}
	if schedule != 0 {
		return "pull request run carries a schedule"
	}
	if denied != "" {
		return "pull request user " + denied
	}
	raw, ok := run["event_payload"].(string)
	if !ok {
		return "invalid pull request payload"
	}
	parsed, err := decodeStrictJSON([]byte(raw))
	if err != nil {
		return "invalid pull request payload"
	}
	payload, ok := parsed.(map[string]any)
	if !ok {
		return "invalid pull request payload"
	}
	action, ok := payload["action"].(string)
	if !ok || (action != "opened" && action != "synchronized") {
		return "pull request action is not opened or synchronized"
	}
	pr, ok := payload["pull_request"].(map[string]any)
	if !ok {
		return "invalid pull request payload"
	}
	flow, ok := exactInt(pr["flow"])
	if !ok || !((flow == 0 && !isForkPR) || (flow == 1 && isForkPR)) {
		return "pull request flow is inconsistent"
	}
	head, okHead := pr["head"].(map[string]any)
	base, okBase := pr["base"].(map[string]any)
	if !okHead || !okBase {
		return "invalid pull request payload"
	}
	headRepo, okHeadRepo := head["repo"].(map[string]any)
	baseRepo, okBaseRepo := base["repo"].(map[string]any)
	if !okHeadRepo || !okBaseRepo {
		return "pull request head repository missing"
	}
	headRepoID, ok1 := exactInt(headRepo["id"])
	baseRepoID, ok2 := exactInt(baseRepo["id"])
	headRepoID2, ok3 := exactInt(head["repo_id"])
	baseRepoID2, ok4 := exactInt(base["repo_id"])
	if !ok1 || !ok2 || !ok3 || !ok4 ||
		headRepoID != repoID || baseRepoID != repoID || headRepoID2 != repoID || baseRepoID2 != repoID {
		return "pull request repository mismatch"
	}
	payloadRepo, okPayloadRepo := payload["repository"].(map[string]any)
	if !okPayloadRepo {
		return "invalid pull request payload"
	}
	if id, ok := exactInt(payloadRepo["id"]); !ok || id != repoID {
		return "pull request repository mismatch"
	}
	if baseRef, ok := base["ref"].(string); !ok || baseRef != defaultBranch {
		return "pull request base is not the default branch"
	}
	poster, okPoster := pr["user"].(map[string]any)
	if !okPoster {
		return "invalid pull request payload"
	}
	if reason := trustUserDenial(poster, trustIDs); reason != "" {
		return "pull request poster " + reason
	}
	if posterID, ok := exactInt(poster["id"]); !ok || posterID != gotUserID {
		return "pull request poster differs from the trigger user"
	}
	sender, okSender := payload["sender"].(map[string]any)
	if !okSender {
		return "invalid pull request payload"
	}
	if senderID, ok := exactInt(sender["id"]); !ok || senderID != gotUserID {
		return "pull request sender differs from the trigger user"
	}
	if reason := trustUserDenial(sender, trustIDs); reason != "" {
		return "pull request sender " + reason
	}
	commitSHA, _ := run["commit_sha"].(string)
	headSHA, ok := head["sha"].(string)
	if !ok || headSHA == "" || headSHA != commitSHA {
		return "pull request head sha differs from the run commit"
	}
	number, ok := exactInt(payload["number"])
	if !ok || number <= 0 {
		return "invalid pull request payload"
	}
	if prNumber, ok := exactInt(pr["number"]); !ok || prNumber != number {
		return "pull request number mismatch"
	}
	if prettyref, _ := run["prettyref"].(string); prettyref != fmt.Sprintf("#%d", number) {
		return "pull request prettyref mismatch"
	}
	headRef, ok := head["ref"].(string)
	if !ok {
		return "invalid pull request payload"
	}
	if flow == 1 {
		if headRef != fmt.Sprintf("refs/pull/%d/head", number) {
			return "pull request head ref mismatch"
		}
		// The label is not part of the binding (head.ref, head.sha, the repo ids and the pins are):
		// v15 blanks it for AGit (services/convert/pull.go `Head.Name = ""`), v17 fills it with the
		// head branch (`<login>/<topic>`), so both shapes are accepted, as long as it is a string.
		if _, ok := head["label"].(string); !ok {
			return "pull request head ref mismatch"
		}
	} else {
		label, ok := head["label"].(string)
		if !ok || headRef == "" || headRef != label || strings.HasPrefix(headRef, "refs/pull/") {
			return "pull request head ref mismatch"
		}
	}
	return ""
}

// protectionGap returns "" if only trust.users can change the default branch, else a fixed reason.
// Malformed rules return APIError.
//
// Forgejo v15.0.12 applies the first matching rule, exact names before globs (models/git/protected_branch_list.go
// sort, GetFirstMatched; exact names compare case-insensitively). Only an exact-name rule for the default branch
// is accepted, so no glob semantics are emulated here. Writes to a protected branch (routers/private/
// hook_pre_receive.go:360-490) are a direct push, allowed by CanUserPush (no admin bypass), or a PR merge, allowed
// by IsUserMergeWhitelisted, which falls back to plain write access without a merge allowlist. A push that only
// touches unprotected_file_patterns skips the push allowlist. Write deploy keys are refused separately.
// Whitelist names list only accounts and teams that currently have read access (services/convert/convert.go
// ToBranchProtection), which is the set that can write today.
func protectionGap(rules []map[string]any, branch string, users map[string]bool) (string, error) {
	var matched []map[string]any
	hasNonASCIIPlainRule := false
	for _, rule := range rules {
		name, ok := rule["rule_name"].(string)
		if !ok {
			return "", newAPIError("Forgejo branch protections: unexpected rule metadata")
		}
		if !strings.ContainsAny(name, globSpecial) {
			if !isASCII(name) {
				// Conservatively treat non-ASCII plain rule names as potentially colliding under
				// full Unicode casefold (e.g. straße vs strasse) while never trusting a non-ASCII rule.
				hasNonASCIIPlainRule = true
			} else if isASCII(branch) && asciiLower(name) == asciiLower(branch) {
				matched = append(matched, rule)
			}
		}
	}
	if !isASCII(branch) || hasNonASCIIPlainRule || len(matched) != 1 {
		return "default branch has no single branch protection rule of its own", nil
	}
	rule := matched[0]

	push, ok1 := rule["enable_push"].(bool)
	pushList, ok2 := rule["enable_push_whitelist"].(bool)
	mergeList, ok3 := rule["enable_merge_whitelist"].(bool)
	unprotected, ok4 := rule["unprotected_file_patterns"].(string)
	if !ok1 || !ok2 || !ok3 || !ok4 {
		return "", newAPIError("Forgejo branch protections: unexpected rule metadata")
	}

	listKeys := []string{
		"merge_whitelist_usernames",
		"merge_whitelist_teams",
		"push_whitelist_usernames",
		"push_whitelist_teams",
	}
	lists := make([][]string, len(listKeys))
	for i, key := range listKeys {
		rawList, ok := rule[key].([]any)
		if !ok {
			return "", newAPIError("Forgejo branch protections: unexpected rule metadata")
		}
		strs := make([]string, len(rawList))
		for j, item := range rawList {
			s, ok := item.(string)
			if !ok {
				return "", newAPIError("Forgejo branch protections: unexpected rule metadata")
			}
			strs[j] = s
		}
		lists[i] = strs
	}

	// With pushes off, CanUserPush refuses everyone before it reads the push allowlist.
	names := slices.Clone(lists[0])
	teams := slices.Clone(lists[1])
	if push {
		names = append(names, lists[2]...)
		teams = append(teams, lists[3]...)
	}
	if push && !pushList {
		return "default branch protection lets every writer push", nil
	}
	if !mergeList {
		return "default branch protection lets every writer merge", nil
	}
	if strings.TrimSpace(unprotected) != "" {
		return "default branch protection has unprotected file patterns", nil
	}
	if len(teams) > 0 {
		return "default branch protection allows a team", nil
	}
	for _, name := range names {
		if !matches(loginNameRe, name) || !users[asciiLower(name)] {
			return "default branch protection allows a user outside trust.users", nil
		}
	}
	return "", nil
}
