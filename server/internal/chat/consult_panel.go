package chat

import (
	"context"
	"sort"
	"strings"

	"nuan/internal/store"
)

// Admin settings for the consult panel. Empty values mean "pick automatically".
const (
	SettingConsultLeadModel    = "consult_lead_model_id"
	SettingConsultExpertModels = "consult_expert_model_ids" // comma-separated, in the admin's order
	SettingConsultDailyLimit   = "consult_daily_limit"      // per member per day; "" = ConsultDefaultDailyCap, "0" = no limit
	SettingConsultCrossReview  = "consult_cross_review"     // "0" = off; anything else (including unset) = on

	ConsultMinExperts = consultMinExpertsNeeded
	ConsultMaxExperts = consultMaxExperts
)

// ParseConsultExpertIDs splits the stored expert list, dropping blanks and duplicates.
func ParseConsultExpertIDs(raw string) []string {
	var out []string
	seen := map[string]bool{}
	for _, id := range strings.Split(raw, ",") {
		if id = strings.TrimSpace(id); id != "" && !seen[id] {
			seen[id] = true
			out = append(out, id)
		}
	}
	return out
}

// consultPanel returns the experts for one consult. The admin's chosen models come first;
// any that are disabled are skipped and the panel is topped up automatically, so switching
// a provider off never silently breaks consults.
func (s *Service) consultPanel(ctx context.Context) []consultExpert {
	cands, err := s.buildRouteCandidates(ctx, false)
	if err != nil {
		return nil
	}
	byID := make(map[string]RouteCandidate, len(cands))
	for _, c := range cands {
		byID[c.Model.ID] = c
	}
	var picked []RouteCandidate
	used := map[string]bool{}
	raw, _ := s.Store.GetSetting(ctx, SettingConsultExpertModels)
	configured := ParseConsultExpertIDs(raw)
	for _, id := range configured {
		if c, ok := byID[id]; ok && len(picked) < consultMaxExperts {
			picked, used[id] = append(picked, c), true
		}
	}
	// Auto mode fills the whole panel; a configured panel is only topped up to the minimum.
	want := consultMaxExperts
	if len(configured) > 0 {
		want = consultMinExpertsNeeded
	}
	for _, c := range autoConsultPicks(cands, picked) {
		if len(picked) >= want {
			break
		}
		if !used[c.Model.ID] {
			picked, used[c.Model.ID] = append(picked, c), true
		}
	}
	return assignConsultRoles(picked)
}

func consultVendor(c RouteCandidate) string {
	if v := strings.ToLower(strings.TrimSpace(c.Profile.Vendor)); v != "" {
		return v
	}
	// Unknown vendors still count, but each model is its own voice.
	return "other:" + c.Model.ID
}

// autoConsultPicks ranks the strongest model of each vendor not already on the panel,
// big three first (they are why families want a panel), then by capability.
func autoConsultPicks(cands, already []RouteCandidate) []RouteCandidate {
	have := map[string]bool{}
	for _, c := range already {
		have[consultVendor(c)] = true
	}
	best := map[string]RouteCandidate{}
	for _, c := range cands {
		v := consultVendor(c)
		if have[v] {
			continue
		}
		if cur, ok := best[v]; !ok || c.Profile.RankScore() > cur.Profile.RankScore() {
			best[v] = c
		}
	}
	out := make([]RouteCandidate, 0, len(best))
	for _, c := range best {
		out = append(out, c)
	}
	sort.Slice(out, func(i, j int) bool {
		pi, pj := consultVendorRank(consultVendor(out[i])), consultVendorRank(consultVendor(out[j]))
		if pi != pj {
			return pi > pj
		}
		if ri, rj := out[i].Profile.RankScore(), out[j].Profile.RankScore(); ri != rj {
			return ri > rj
		}
		return out[i].Model.ID < out[j].Model.ID
	})
	return out
}

func consultVendorRank(v string) int {
	switch v {
	case "anthropic", "openai", "google":
		return 2
	}
	if strings.HasPrefix(v, "other:") {
		return 0
	}
	return 1
}

// assignConsultRoles gives each role to the first panelist from its preferred vendor, then fills
// the rest in panel order. With fewer experts than roles, earlier roles win (actionable advice first).
func assignConsultRoles(panel []RouteCandidate) []consultExpert {
	roles := consultRoles[:min(len(panel), len(consultRoles))]
	owner := make([]int, len(roles))
	taken := make([]bool, len(panel))
	for ri, r := range roles {
		owner[ri] = -1
		for pi, c := range panel {
			if !taken[pi] && consultVendor(c) == r.PreferVendor {
				owner[ri], taken[pi] = pi, true
				break
			}
		}
	}
	for ri := range roles {
		if owner[ri] >= 0 {
			continue
		}
		for pi := range panel {
			if !taken[pi] {
				owner[ri], taken[pi] = pi, true
				break
			}
		}
	}
	out := make([]consultExpert, 0, len(roles))
	for ri, r := range roles {
		c := panel[owner[ri]]
		out = append(out, consultExpert{Model: c.Model, Provider: c.Provider, Vendor: c.Profile.Vendor, Role: r})
	}
	return out
}

// consultLead picks the chairing model for turns where the family explicitly asked for a consult:
// the admin's choice if usable, else the strongest tool-capable Claude, whose calm judgement suits
// synthesis. Nil keeps the turn's model.
func (s *Service) consultLead(ctx context.Context) (*store.Model, *store.Provider) {
	if id, _ := s.Store.GetSetting(ctx, SettingConsultLeadModel); strings.TrimSpace(id) != "" {
		if m, p, ok := s.usableModel(ctx, strings.TrimSpace(id)); ok && m.Tools && !s.toolsRejected(m) {
			return m, p
		}
	}
	cands, err := s.buildRouteCandidates(ctx, false)
	if err != nil {
		return nil, nil
	}
	var pick *RouteCandidate
	for i := range cands {
		c := &cands[i]
		if c.Profile.Vendor != "anthropic" || !c.CanTools {
			continue
		}
		if pick == nil || c.Profile.RankScore() > pick.Profile.RankScore() {
			pick = c
		}
	}
	if pick == nil {
		return nil, nil
	}
	return pick.Model, pick.Provider
}
