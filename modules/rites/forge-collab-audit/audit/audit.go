package main

import (
	"errors"
	"fmt"
	"slices"
	"strings"
)

// Finding is one account that can write somewhere it is not expected to.
type Finding struct {
	Repo  string // owner/name, or "*" for a site administrator
	User  string
	Level string // write, admin, owner, "site admin", or "units repo.code=write,..."
	Via   string // collaborator, team <org>/<name>, or account
}

func (f Finding) String() string {
	if f.Repo == "*" {
		return fmt.Sprintf("%s is a site administrator (admin on every repository)", f.User)
	}
	return fmt.Sprintf("%s: %s has %s (%s)", f.Repo, f.User, f.Level, f.Via)
}

// Allow is the list of grants that are expected: a bare login is allowed everywhere (and as a site admin),
// owner/name:login only on that repository. Logins compare case-insensitively, as Forgejo's do.
type Allow struct {
	global  map[string]bool
	perRepo map[string]bool
}

func parseAllow(entries []string) (Allow, error) {
	a := Allow{global: map[string]bool{}, perRepo: map[string]bool{}}
	for _, e := range entries {
		if repo, login, ok := strings.Cut(e, ":"); ok {
			if !repoRe.MatchString(repo) || !loginRe.MatchString(login) {
				return Allow{}, fmt.Errorf("invalid -allow %q (want login or owner/name:login)", e)
			}
			a.perRepo[strings.ToLower(repo+":"+login)] = true
			continue
		}
		if !loginRe.MatchString(e) {
			return Allow{}, fmt.Errorf("invalid -allow %q (want login or owner/name:login)", e)
		}
		a.global[strings.ToLower(e)] = true
	}
	return a, nil
}

func (a Allow) allows(repo, login string) bool {
	l := strings.ToLower(login)
	return a.global[l] || a.perRepo[strings.ToLower(repo)+":"+l]
}

// Result is what one audit saw: the findings and enough counts to show it looked.
type Result struct {
	Findings                         []Finding
	Repos, Orgs, Teams, Collaborator int
}

// elevated is true for an access level that can change a repository.
func elevated(level string) bool {
	switch strings.ToLower(level) {
	case "write", "admin", "owner":
		return true
	}
	return false
}

// teamLevel is the elevated access a team grants, or "" when it grants none. Teams made since Forgejo's
// per-unit permissions usually carry permission "none" and the real access in units_map.
func teamLevel(t Team) string {
	if elevated(t.Permission) {
		return strings.ToLower(t.Permission)
	}
	var units []string
	for unit, level := range t.UnitsMap {
		if elevated(level) {
			units = append(units, unit+"="+strings.ToLower(level))
		}
	}
	if len(units) == 0 {
		return ""
	}
	slices.Sort(units)
	return "units " + strings.Join(units, ",")
}

// Audit lists every account that can write to a repository it does not own, through a collaborator grant or
// an organisation team, plus every site administrator, and drops what allow expects.
//
// It refuses to run with a token whose account is not a site admin: such a token sees only part of the
// forge, and a clean report from it would be false comfort.
func Audit(c *Client, allow Allow) (Result, error) {
	var res Result
	me, err := c.CurrentUser()
	if err != nil {
		return res, err
	}
	if !me.IsAdmin {
		return res, fmt.Errorf("the token's account %s is not a site administrator, so it cannot see every repository", me.Login)
	}

	add := func(repo, owner, user, level, via string) {
		if strings.EqualFold(user, owner) || allow.allows(repo, user) {
			return
		}
		res.Findings = append(res.Findings, Finding{Repo: repo, User: user, Level: level, Via: via})
	}

	admins, err := c.SiteAdmins()
	if err != nil {
		return res, err
	}
	for _, u := range admins {
		if !allow.global[strings.ToLower(u.Login)] {
			res.Findings = append(res.Findings, Finding{Repo: "*", User: u.Login, Level: "site admin", Via: "account"})
		}
	}

	repos, err := c.Repos()
	if err != nil {
		return res, err
	}
	if len(repos) == 0 {
		return res, errors.New("the forge listed no repositories")
	}
	res.Repos = len(repos)

	byOwner := map[string][]Repo{}
	for _, r := range repos {
		if r.Owner == nil || r.Owner.Login == "" || !repoRe.MatchString(r.FullName) {
			return res, fmt.Errorf("repository %q: unexpected metadata", r.FullName)
		}
		owner := r.Owner.Login
		byOwner[owner] = append(byOwner[owner], r)

		collaborators, err := c.Collaborators(r.FullName)
		if err != nil {
			return res, err
		}
		for _, u := range collaborators {
			res.Collaborator++
			level, err := c.Permission(r.FullName, u.Login)
			if err != nil {
				return res, err
			}
			if elevated(level) {
				add(r.FullName, owner, u.Login, strings.ToLower(level), "collaborator")
			}
		}
	}

	owners := make([]string, 0, len(byOwner))
	for o := range byOwner {
		owners = append(owners, o)
	}
	slices.Sort(owners)
	for _, owner := range owners {
		isOrg, err := c.IsOrg(owner)
		if err != nil {
			return res, err
		}
		if !isOrg {
			continue
		}
		res.Orgs++
		teams, err := c.Teams(owner)
		if err != nil {
			return res, err
		}
		for _, t := range teams {
			res.Teams++
			level := teamLevel(t)
			if level == "" {
				continue
			}
			members, err := c.TeamMembers(t.ID)
			if err != nil {
				return res, err
			}
			if len(members) == 0 {
				continue
			}
			teamRepos := byOwner[owner]
			if !t.IncludesAllRepositories {
				if teamRepos, err = c.TeamRepos(t.ID); err != nil {
					return res, err
				}
			}
			for _, r := range teamRepos {
				for _, m := range members {
					add(r.FullName, owner, m.Login, level, "team "+owner+"/"+t.Name)
				}
			}
		}
	}

	slices.SortFunc(res.Findings, func(a, b Finding) int {
		return strings.Compare(a.Repo+"\x00"+a.User+"\x00"+a.Via, b.Repo+"\x00"+b.User+"\x00"+b.Via)
	})
	return res, nil
}
