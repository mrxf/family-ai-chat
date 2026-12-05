package chat

import (
	"encoding/json"
	"fmt"
	"strings"
	"sync"
	"sync/atomic"
	"testing"

	"nuan/internal/llm"
	"nuan/internal/store"
)

// consultFixture registers one provider with a model per vendor plus a weaker Claude,
// so the panel must pick the strongest model of each vendor.
func consultFixture(t *testing.T, up *fakeUpstream) (*Service, *store.User, *store.Conversation, map[string]*store.Model) {
	t.Helper()
	s, u, c := contextFixture(t)
	ctx := t.Context()
	prov := &store.Provider{Name: "mock", Kind: "openai", BaseURL: "https://mock.local/v1", APIKey: "k", Enabled: true}
	if err := s.Store.UpsertProvider(ctx, prov); err != nil {
		t.Fatal(err)
	}
	s.clients[fmt.Sprintf("%s@%d", prov.ID, prov.UpdatedAt)] = up.client("openai")
	models := map[string]*store.Model{}
	for _, spec := range []struct{ key, upstream, name string }{
		{"opus", "claude-opus-5-5", "Claude Opus 5.5"},
		{"haiku", "claude-haiku-5-5", "Claude Haiku 5.5"},
		{"gpt", "gpt-6-astra", "GPT Astra"},
		{"gemini", "gemini-4-carbon", "Gemini Carbon"},
		{"deepseek", "deepseek-flash", "DeepSeek Flash"},
	} {
		m := &store.Model{ProviderID: prov.ID, Kind: store.KindChat, UpstreamModel: spec.upstream, DisplayName: spec.name,
			Tools: true, Enabled: true, ContextWindow: 128000, MaxOutput: 2048}
		if err := s.Store.UpsertModel(ctx, m); err != nil {
			t.Fatal(err)
		}
		models[spec.key] = m
	}
	_ = s.Store.SetSetting(ctx, "default_model_id", models["deepseek"].ID)
	return s, u, c, models
}

func TestConsultPanelPicksStrongestPerVendorAndMatchesRoles(t *testing.T) {
	s, _, _, models := consultFixture(t, &fakeUpstream{})
	panel := s.consultPanel(t.Context())
	if len(panel) != 3 {
		t.Fatalf("expected 3 experts, got %d", len(panel))
	}
	want := map[string]string{"action": models["gemini"].ID, "risk": models["gpt"].ID, "assess": models["opus"].ID}
	for _, e := range panel {
		if want[e.Role.Key] != e.Model.ID {
			t.Errorf("role %s got %s", e.Role.Key, e.Model.UpstreamModel)
		}
	}
	lead, _ := s.consultLead(t.Context())
	if lead == nil || lead.ID != models["opus"].ID {
		t.Fatalf("expected Opus to chair, got %+v", lead)
	}
}

func TestAssignConsultRolesWithTwoVendorsKeepsActionAndRisk(t *testing.T) {
	got := assignConsultRoles([]RouteCandidate{
		{Model: &store.Model{ID: "a"}, Profile: llm.ModelProfile{Vendor: "anthropic"}},
		{Model: &store.Model{ID: "d"}, Profile: llm.ModelProfile{Vendor: "deepseek"}},
	})
	if len(got) != 2 {
		t.Fatalf("got %d experts", len(got))
	}
	roles := map[string]bool{}
	for _, e := range got {
		roles[e.Role.Key] = true
	}
	if !roles["action"] || !roles["risk"] {
		t.Fatalf("two experts should cover action and risk, got %v", roles)
	}
}

func TestConsultPanelHonoursAdminChoiceAndTopsUpWhenDisabled(t *testing.T) {
	s, _, _, models := consultFixture(t, &fakeUpstream{})
	ctx := t.Context()
	// Two models from the same vendor are allowed: the admin may only have one provider's keys.
	_ = s.Store.SetSetting(ctx, SettingConsultExpertModels, models["deepseek"].ID+","+models["haiku"].ID+","+models["opus"].ID)
	_ = s.Store.SetSetting(ctx, SettingConsultLeadModel, models["gemini"].ID)

	panel := s.consultPanel(ctx)
	got := map[string]string{}
	for _, e := range panel {
		got[e.Model.ID] = e.Role.Key
	}
	if len(panel) != 3 || got[models["haiku"].ID] != "assess" || got[models["deepseek"].ID] == "" || got[models["opus"].ID] == "" {
		t.Fatalf("admin panel not honoured: %v", got)
	}
	if lead, _ := s.consultLead(ctx); lead == nil || lead.ID != models["gemini"].ID {
		t.Fatalf("admin lead not honoured: %+v", lead)
	}

	// Disabling configured experts leaves one; the panel tops up to the minimum automatically.
	for _, k := range []string{"haiku", "opus"} {
		m := models[k]
		m.Enabled = false
		_ = s.Store.UpsertModel(ctx, m)
	}
	panel = s.consultPanel(ctx)
	if len(panel) != 2 || (panel[0].Model.ID != models["deepseek"].ID && panel[1].Model.ID != models["deepseek"].ID) {
		t.Fatalf("expected deepseek plus one automatic pick, got %+v", panel)
	}
}

func TestForcedConsultSwitchesLeadRunsPanelAndStoresCard(t *testing.T) {
	var streamSeq atomic.Int32
	var mu sync.Mutex
	var streams []recordedCall
	expertModels := map[string]bool{}
	up := &fakeUpstream{handler: func(call recordedCall) (string, string) {
		if !call.Stream {
			mu.Lock()
			defer mu.Unlock()
			for _, m := range call.Messages {
				if text, _ := m.Content.(string); m.Role == "system" && strings.Contains(text, "会诊") {
					expertModels[call.Model] = true
					return "", "意见来自 " + call.Model + "\n信心：中"
				}
			}
			return "", "宝宝发育"
		}
		mu.Lock()
		streams = append(streams, call)
		mu.Unlock()
		if streamSeq.Add(1) == 1 {
			args, _ := json.Marshal(map[string]string{"case": "孩子 14 个月，还不会独立走路，能扶站。", "question": "需要担心吗？"})
			chunk, _ := json.Marshal(map[string]any{"choices": []any{map[string]any{"delta": map[string]any{"tool_calls": []any{map[string]any{
				"index": 0, "id": "call_consult", "type": "function",
				"function": map[string]any{"name": consultExpertsTool.Name, "arguments": string(args)},
			}}}}}})
			return "data: " + string(chunk) + "\n\ndata: [DONE]\n\n", ""
		}
		return `data: {"choices":[{"delta":{"content":"**结论**：目前属于正常范围。"},"finish_reason":"stop"}]}` + "\n\ndata: [DONE]\n\n", ""
	}}
	s, u, c, models := consultFixture(t, up)
	ctx := t.Context()

	res, err := s.Send(ctx, u, SendInput{ConversationID: c.ID, Content: "孩子14个月还不会走路，正常吗？", Consult: true})
	if err != nil {
		t.Fatal(err)
	}
	if r := s.Hub.Get(res.Assistant.ID); r != nil {
		<-r.Done()
	}

	if len(streams) != 2 {
		t.Fatalf("expected tool round + synthesis round, got %d streams", len(streams))
	}
	first := streams[0]
	if first.Model != models["opus"].UpstreamModel {
		t.Fatalf("lead should switch to Opus, got %s", first.Model)
	}
	sys, _ := first.Messages[0].Content.(string)
	if !strings.Contains(sys, "本条消息已开启专家会诊") {
		t.Fatal("forced consult note missing from system prompt")
	}
	hasTool := false
	for _, tl := range first.Tools {
		hasTool = hasTool || tl.Function.Name == consultExpertsTool.Name
	}
	if !hasTool {
		t.Fatal("consult_experts should be offered without loading the skill")
	}
	for _, m := range []string{"opus", "gpt", "gemini"} {
		if !expertModels[models[m].UpstreamModel] {
			t.Errorf("expert %s was not consulted (got %v)", m, expertModels)
		}
	}
	toolMsg := ""
	for _, m := range streams[1].Messages {
		if m.Role == "tool" {
			toolMsg, _ = m.Content.(string)
		}
	}
	if !strings.Contains(toolMsg, "意见来自 gpt-6-astra") || !strings.Contains(toolMsg, "主治负责人") {
		t.Fatalf("synthesis round missing opinions or guide: %q", toolMsg)
	}

	msg, err := s.Store.GetMessageForUser(ctx, res.Assistant.ID, u.ID)
	if err != nil {
		t.Fatal(err)
	}
	if msg.ModelID == nil || *msg.ModelID != models["opus"].ID {
		t.Fatalf("reply should be attributed to the lead, got %v", msg.ModelID)
	}
	if len(msg.Components) != 1 || msg.Components[0].Kind != consultComponentKind {
		t.Fatalf("expected one consult card, got %+v", msg.Components)
	}
	var card consultCardData
	if err := json.Unmarshal(msg.Components[0].Data, &card); err != nil || len(card.Experts) != 3 || card.Question != "需要担心吗？" {
		t.Fatalf("bad card: %+v err=%v", card, err)
	}
	for _, e := range card.Experts {
		if e.Status != "done" || !strings.Contains(e.Opinion, "意见来自") {
			t.Errorf("expert %s: %+v", e.Model, e)
		}
	}
}

func TestConsultDailyCapAndPanelTooSmall(t *testing.T) {
	s, u, _, models := consultFixture(t, &fakeUpstream{})
	ctx := t.Context()
	_ = s.Store.SetSetting(ctx, SettingConsultDailyLimit, "1")
	if ok, _ := s.reserveConsult(ctx, u); !ok {
		t.Fatal("first consult should be allowed")
	}
	if ok, limit := s.reserveConsult(ctx, u); ok || limit != 1 {
		t.Fatalf("second consult should be refused, ok=%v limit=%d", ok, limit)
	}
	if ok, _ := s.reserveConsult(ctx, &store.User{ID: "admin", Role: "admin"}); !ok {
		t.Fatal("admins are not capped")
	}

	for _, k := range []string{"haiku", "gpt", "gemini", "deepseek"} {
		m := models[k]
		m.Enabled = false
		if err := s.Store.UpsertModel(ctx, m); err != nil {
			t.Fatal(err)
		}
	}
	turn := &toolTurn{user: &store.User{ID: "u2", Role: "member"}, run: &Run{MessageID: "m1"}}
	out := s.execConsultCall(ctx, turn, `{"case":"x","question":"y"}`)
	if !strings.Contains(out, "不足两家") {
		t.Fatalf("single-vendor setup should decline politely, got %q", out)
	}
}

// crossReviewUpstream scripts a lead that consults, then follows up on a disagreement, then answers.
func crossReviewUpstream(followup bool, streams *[]recordedCall, mu *sync.Mutex) *fakeUpstream {
	var seq atomic.Int32
	toolCall := func(name string, args any) string {
		raw, _ := json.Marshal(args)
		chunk, _ := json.Marshal(map[string]any{"choices": []any{map[string]any{"delta": map[string]any{"tool_calls": []any{map[string]any{
			"index": 0, "id": "call_" + name, "type": "function", "function": map[string]any{"name": name, "arguments": string(raw)},
		}}}}}})
		return "data: " + string(chunk) + "\n\ndata: [DONE]\n\n"
	}
	return &fakeUpstream{handler: func(call recordedCall) (string, string) {
		if !call.Stream {
			all := ""
			for _, m := range call.Messages {
				text, _ := m.Content.(string)
				all += text
			}
			switch {
			case strings.Contains(all, "主治指出的分歧"):
				return "", "回应来自 " + call.Model + "\n立场：部分修正"
			case strings.Contains(all, "会诊"):
				return "", "意见来自 " + call.Model
			}
			return "", "标题"
		}
		mu.Lock()
		*streams = append(*streams, call)
		mu.Unlock()
		switch n := seq.Add(1); {
		case n == 1:
			return toolCall(consultExpertsTool.Name, map[string]string{"case": "孩子 14 个月不会走。", "question": "要紧吗？"}), ""
		case n == 2 && followup:
			return toolCall(consultFollowupTool.Name, map[string]any{"disagreement": "一方认为正常，一方建议就医。", "experts": []string{"GPT Astra", "Gemini Carbon"}}), ""
		}
		return `data: {"choices":[{"delta":{"content":"**结论**：先观察。"},"finish_reason":"stop"}]}` + "\n\ndata: [DONE]\n\n", ""
	}}
}

func TestConsultCrossReviewRoundUpdatesCardAndFeedsSynthesis(t *testing.T) {
	var mu sync.Mutex
	var streams []recordedCall
	s, u, c, _ := consultFixture(t, crossReviewUpstream(true, &streams, &mu))
	res, err := s.Send(t.Context(), u, SendInput{ConversationID: c.ID, Content: "孩子14个月还不会走路", Consult: true})
	if err != nil {
		t.Fatal(err)
	}
	<-s.Hub.Get(res.Assistant.ID).Done()

	if len(streams) != 3 {
		t.Fatalf("expected consult, follow-up and synthesis rounds, got %d", len(streams))
	}
	offered := false
	for _, tl := range streams[1].Tools {
		offered = offered || tl.Function.Name == consultFollowupTool.Name
	}
	if !offered {
		t.Fatal("follow-up tool should unlock after the first round")
	}
	last := ""
	for _, m := range streams[2].Messages {
		if m.Role == "tool" {
			last, _ = m.Content.(string)
		}
	}
	if !strings.Contains(last, "第二轮") || !strings.Contains(last, "回应来自 gpt-6-astra") || strings.Contains(last, "回应来自 claude") {
		t.Fatalf("synthesis should see only the targeted rebuttals: %q", last)
	}

	msg, _ := s.Store.GetMessageForUser(t.Context(), res.Assistant.ID, u.ID)
	var card consultCardData
	if len(msg.Components) != 1 || json.Unmarshal(msg.Components[0].Data, &card) != nil {
		t.Fatalf("components: %+v", msg.Components)
	}
	if card.Disagreement == "" {
		t.Fatal("card should record the disagreement")
	}
	rebutted := 0
	for _, e := range card.Experts {
		if e.RebuttalStatus == "done" {
			rebutted++
			if !strings.Contains(e.Rebuttal, "回应来自") {
				t.Errorf("rebuttal of %s: %q", e.Model, e.Rebuttal)
			}
		}
	}
	if rebutted != 2 {
		t.Fatalf("expected 2 rebuttals, got %d: %+v", rebutted, card.Experts)
	}
}

func TestConsultCrossReviewSwitchOffKeepsOneRound(t *testing.T) {
	var mu sync.Mutex
	var streams []recordedCall
	s, u, c, _ := consultFixture(t, crossReviewUpstream(false, &streams, &mu))
	_ = s.Store.SetSetting(t.Context(), SettingConsultCrossReview, "0")
	res, err := s.Send(t.Context(), u, SendInput{ConversationID: c.ID, Content: "孩子14个月还不会走路", Consult: true})
	if err != nil {
		t.Fatal(err)
	}
	<-s.Hub.Get(res.Assistant.ID).Done()
	for _, tl := range streams[1].Tools {
		if tl.Function.Name == consultFollowupTool.Name {
			t.Fatal("follow-up must not be offered when the admin switched cross-review off")
		}
	}
	tool := ""
	for _, m := range streams[1].Messages {
		if m.Role == "tool" {
			tool, _ = m.Content.(string)
		}
	}
	if strings.Contains(tool, "consult_followup") {
		t.Fatal("first-round result should not mention the follow-up when it is off")
	}
}

func TestPickFollowupTargetsFallsBackToEveryoneWhoAnswered(t *testing.T) {
	ops := []consultOpinion{{Model: "Gemini Carbon", Status: "done"}, {Model: "GPT Astra", Status: "done"}, {Model: "Claude Opus", Status: "error"}}
	if got := pickFollowupTargets(ops, []string{"gpt astra", "claude opus"}); len(got) != 2 || got[0] != 0 || got[1] != 1 {
		t.Fatalf("a failed expert cannot be targeted, so fall back to all answered: %v", got)
	}
	if got := pickFollowupTargets(ops, []string{"GPT", "Gemini"}); len(got) != 2 || got[0] != 1 || got[1] != 0 {
		t.Fatalf("partial names should match in the lead's order: %v", got)
	}
}
