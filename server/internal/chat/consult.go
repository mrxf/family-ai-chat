package chat

import (
	"context"
	"encoding/json"
	"fmt"
	"strconv"
	"strings"
	"sync"
	"time"

	"nuan/internal/llm"
	"nuan/internal/skills"
	"nuan/internal/store"
)

// 会诊模式：主模型（主治）把问题整理成病例，并行请教不同厂商的顶级模型，
// 再按固定结构汇总。不同厂商分到不同角色，是为了让各家的说话偏差落在有用的位置上
// （偏谨慎的去找风险信号、偏积极的去出主意），而不是三份同题作答再取平均。

const (
	skillKeyConsult         = "consult"
	consultMaxExperts       = 3
	consultExpertTimeout    = 150 * time.Second
	ConsultDefaultDailyCap  = 20
	consultComponentKind    = "consult"
	consultMaxBriefRunes    = 6000
	consultMaxOpinionRunes  = 4000
	consultMaxCallsPerTurn  = 1
	consultMinExpertsNeeded = 2
)

var consultExpertsTool = llm.Tool{
	Name: "consult_experts",
	Description: "专家会诊：把整理好的病例并行发给多位不同厂商的顶级模型，分别从「客观评估」「风险把关」「行动方案」角度独立给意见，" +
		"返回全部意见供你汇总。专家看不到对话和记忆，case 必须自包含。每轮最多调用一次，耗时约半分钟到一分钟。",
	Parameters: map[string]any{
		"type": "object",
		"properties": map[string]any{
			"case": map[string]any{
				"type":        "string",
				"description": "自包含的情况说明：所有与判断相关的事实（年龄/月龄、具体表现、持续多久、已经做过什么、家里条件等）。用「孩子」「家长」等称呼代替真实姓名。",
			},
			"question": map[string]any{
				"type":        "string",
				"description": "家人真正想得到答案的核心问题，一两句话。",
			},
		},
		"required":             []string{"case", "question"},
		"additionalProperties": false,
	},
}

// consultRole is one angle an expert is asked to cover.
type consultRole struct {
	Key, Label, Brief string
	// Vendor this role suits best: its habitual bias becomes an asset in this role.
	PreferVendor string
}

var consultRoles = []consultRole{
	{Key: "action", Label: "行动方案", PreferVendor: "google",
		Brief: "给出家里现在就能做的具体方案：做什么、怎么做、多久一次、怎么观察效果、多久后复盘。方案要具体到普通家长照着就能做。"},
	{Key: "risk", Label: "风险把关", PreferVendor: "openai",
		Brief: "找出需要警惕的信号和容易被忽视的风险，明确区分「必须马上处理」「几天内处理」「可以先观察」三档，并写清每一档的具体判断标准。既不制造恐慌，也不漏掉真正的危险。"},
	{Key: "assess", Label: "客观评估", PreferVendor: "anthropic",
		Brief: "对照公认的标准、常模、指南或数据，判断当前情况处在什么位置、属于哪一档，说明依据和不确定性。"},
}

const consultExpertPrinciples = `你是一位受邀参与家庭咨询会诊的资深专家。另有其他专家从不同角度独立给出意见，最后由主治负责人汇总后告诉这家人。

你在本次会诊中的分工：「%s」——%s

原则：
1. 实事求是：不要为了让家长高兴而夸大优点，也不要为了规避责任而只说空泛的“建议咨询专业人士”。
2. 需要就医或找专业人士时，写清楚具体指征、紧急程度（立即 / 几天内 / 下次常规检查时）以及该找哪一类专业人士（如挂哪个科）。
3. 给出能马上执行的具体做法，少讲泛泛的道理。
4. 信息不足时，说明还缺哪些关键信息，并分情况给出判断。
5. 结尾单独一行写「信心：高/中/低」，并用一句话说明理由。
6. 控制在 600 字以内，使用 Markdown，直接进入正题，不寒暄、不自我介绍。`

// consultExpert is one model on the panel and the role it covers.
type consultExpert struct {
	Model    *store.Model
	Provider *store.Provider
	Vendor   string
	Role     consultRole
}

// consultOpinion is persisted in the consult component so the family can read every expert's original words.
type consultOpinion struct {
	Model   string `json:"model"`
	Vendor  string `json:"vendor,omitempty"`
	Role    string `json:"role"`
	RoleKey string `json:"role_key"`
	Status  string `json:"status"` // "done" | "error"
	Opinion string `json:"opinion,omitempty"`
	Error   string `json:"error,omitempty"`
	Ms      int64  `json:"ms,omitempty"`
	// Second-round (cross-review) reply, present only when the lead asked this expert to respond.
	Rebuttal       string `json:"rebuttal,omitempty"`
	RebuttalStatus string `json:"rebuttal_status,omitempty"` // "done" | "error"
}

type consultCardData struct {
	Question     string           `json:"question"`
	Disagreement string           `json:"disagreement,omitempty"` // what the lead sent back for cross-review
	Experts      []consultOpinion `json:"experts"`
}

// reserveConsult enforces the per-user daily cap. The count lives in memory: the cap guards
// against runaway cost, so losing it on restart is acceptable.
func (s *Service) reserveConsult(ctx context.Context, u *store.User) (ok bool, limit int) {
	if u == nil || u.Role == "admin" {
		return true, 0
	}
	limit = ConsultDefaultDailyCap
	if v, _ := s.Store.GetSetting(ctx, SettingConsultDailyLimit); strings.TrimSpace(v) != "" {
		if n, err := strconv.Atoi(strings.TrimSpace(v)); err == nil && n >= 0 {
			limit = n
		}
	}
	if limit == 0 {
		return true, 0
	}
	day := startOfDay()
	s.consultMu.Lock()
	defer s.consultMu.Unlock()
	if s.consultUsed == nil {
		s.consultUsed = map[string]consultQuota{}
	}
	q := s.consultUsed[u.ID]
	if q.day != day {
		q = consultQuota{day: day}
	}
	if q.n >= limit {
		return false, limit
	}
	q.n++
	s.consultUsed[u.ID] = q
	return true, limit
}

type consultQuota struct {
	day int64
	n   int
}

func (s *Service) execConsultCall(ctx context.Context, t *toolTurn, rawArgs string) string {
	if t.consultCalls >= consultMaxCallsPerTurn {
		return "本轮已经会诊过了，请直接根据已有的专家意见汇总回答。"
	}
	var args struct {
		Case     string `json:"case"`
		Question string `json:"question"`
	}
	_ = json.Unmarshal([]byte(rawArgs), &args)
	args.Case, args.Question = clip(strings.TrimSpace(args.Case), consultMaxBriefRunes), clip(strings.TrimSpace(args.Question), 500)
	if args.Case == "" || args.Question == "" {
		return "参数错误：请提供自包含的 case（情况说明）和 question（核心问题）。"
	}
	panel := s.consultPanel(ctx)
	if len(panel) < consultMinExpertsNeeded {
		return "当前可用的模型不足两家，无法组织会诊。请直接用你自己的判断认真回答，并用一句话告诉用户这次没能请到其他专家（需要管理员接入更多厂商的模型）。"
	}
	if ok, limit := s.reserveConsult(ctx, t.user); !ok {
		return fmt.Sprintf("今天的专家会诊次数已经用完了（每人每天 %d 次）。请温和地告诉用户，并直接用你自己的判断认真回答。", limit)
	}
	t.consultCalls++

	opinions := make([]consultOpinion, len(panel))
	stepIdx := make([]int, len(panel))
	for i, e := range panel {
		stepIdx[i] = t.run.startStep("consult", "请教"+e.Model.DisplayName+"（"+e.Role.Label+"）", "")
	}
	t.run.setActivity(fmt.Sprintf("正在请 %d 位专家会诊…", len(panel)))

	userMsg := "## 情况说明\n" + args.Case + "\n\n## 家人想知道\n" + args.Question
	var wg sync.WaitGroup
	var mu sync.Mutex
	for i, e := range panel {
		wg.Add(1)
		go func() {
			defer wg.Done()
			started := time.Now()
			text, cost, err := s.askConsultExpert(ctx, e, userMsg)
			op := consultOpinion{Model: e.Model.DisplayName, Vendor: e.Vendor, Role: e.Role.Label, RoleKey: e.Role.Key, Ms: time.Since(started).Milliseconds()}
			if err != nil {
				s.Log.Warn("consult expert failed", "message_id", t.asstID, "model", e.Model.UpstreamModel, "err", err)
				op.Status, op.Error = "error", friendlyError(err)
				t.run.finishStep(stepIdx[i], "error", e.Model.DisplayName+"没能给出意见", "")
			} else {
				op.Status, op.Opinion = "done", clip(text, consultMaxOpinionRunes)
				t.run.finishStep(stepIdx[i], "done", e.Model.DisplayName+"已给出意见（"+e.Role.Label+"）", "")
			}
			mu.Lock()
			opinions[i] = op
			t.cost += cost
			mu.Unlock()
		}()
	}
	wg.Wait()
	t.run.setActivity("")
	if ctx.Err() != nil {
		return "用户停止了会诊。"
	}

	answered := 0
	for _, op := range opinions {
		if op.Status == "done" {
			answered++
		}
	}
	t.postActivity = "主治正在汇总专家意见…"
	if answered == 0 {
		return "所有专家都没能给出意见（上游暂时不可用）。请直接用你自己的判断认真回答，并用一句话说明这次会诊没有成功。"
	}
	cardID := s.addConsultCard(t, consultCardData{Question: args.Question, Experts: opinions})
	// A second round only makes sense with at least two voices to set against each other.
	if answered >= 2 && s.consultCrossReview(ctx) {
		t.consult = &consultSession{cardID: cardID, caseText: args.Case, question: args.Question, panel: panel, opinions: opinions}
		t.unlockedTools = append(t.unlockedTools, consultFollowupTool)
		return formatConsultResult(opinions, consultCrossReviewHint+consultSynthesisGuide)
	}
	return formatConsultResult(opinions, consultSynthesisGuide)
}

// askConsultExpert asks one panelist; one retry without reasoning effort covers models that reject it.
func (s *Service) askConsultExpert(ctx context.Context, e consultExpert, userMsg string) (string, float64, error) {
	ctx, cancel := context.WithTimeout(ctx, consultExpertTimeout)
	defer cancel()
	req := llm.Request{
		Model: e.Model.UpstreamModel,
		Messages: []llm.Message{
			{Role: "system", Content: fmt.Sprintf(consultExpertPrinciples, e.Role.Label, e.Role.Brief)},
			{Role: "user", Content: userMsg},
		},
		ReasoningEffort: effortFor(e.Model, false),
	}
	c := s.client(e.Provider)
	text, usage, err := c.Complete(ctx, req)
	if err != nil && req.ReasoningEffort != "" && isEffortBadRequest(err, req.ReasoningEffort) && ctx.Err() == nil {
		req.ReasoningEffort = fallbackEffort(err, req.ReasoningEffort)
		text, usage, err = c.Complete(ctx, req)
	}
	if err == nil && strings.TrimSpace(text) == "" {
		err = fmt.Errorf("empty reply")
	}
	var cost float64
	if usage != nil {
		cost = usage.Cost
		if cost <= 0 {
			cost = e.Model.EstimateCost(usage.PromptTokens, usage.CompletionTokens)
		}
	}
	return strings.TrimSpace(text), cost, err
}

func (s *Service) addConsultCard(t *toolTurn, data consultCardData) string {
	raw, err := json.Marshal(data)
	if err != nil {
		return ""
	}
	comp := store.MessageComponent{ID: store.NewID(), Kind: consultComponentKind, Pos: -1, Data: raw}
	all := t.run.addComponent(comp)
	pctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := s.Store.SetComponents(pctx, t.asstID, all); err != nil {
		s.Log.Error("save consult card", "message_id", t.asstID, "err", err)
	}
	return comp.ID
}

const consultSynthesisGuide = `---
以上是各位专家的独立意见，完整原文已经作为可展开的「专家意见」卡片展示给用户，不要再大段复述。
请你作为主治负责人汇总出最终答复：
1. 不要平均各方意见，先判断谁的依据更扎实；留意常见偏差——过度乐观或夸奖、为免责而空泛地建议就医、过于冷淡——并加以纠正。
2. 按下面的结构写（用加粗小标题）：
   **结论**：一两句话，明确属于哪一档（例如：正常 / 需要留意 / 建议尽快找专业人士）。
   **专家意见的分歧**：只有真有分歧时才写：谁怎么看、理由是什么；如果进行过第二轮交叉质询，说明双方怎么回应对方、谁修正了立场；最后写你采信哪一方以及为什么。可以直接提模型名。
   **现在就能做的事**：具体到做法、频率和怎么观察效果。
   **什么情况要找医生或专业人士**：列出可以对照的具体信号和紧急程度。
3. 语气温和、有把握，像一位靠谱的朋友，既不吓人，也不盲目夸奖。
4. 如果某位专家没能给出意见，不用解释技术原因，按已有意见汇总即可。`

func formatConsultResult(opinions []consultOpinion, guide string) string {
	var b strings.Builder
	for _, op := range opinions {
		if op.Status != "done" {
			fmt.Fprintf(&b, "### %s（%s）\n（这位专家没能给出意见）\n\n", op.Model, op.Role)
			continue
		}
		fmt.Fprintf(&b, "### %s（%s）\n%s\n\n", op.Model, op.Role, op.Opinion)
	}
	b.WriteString(guide)
	return b.String()
}

// consultForcedNote is appended to the system prompt when the family switched consult on themselves,
// so the lead skips the "shall I ask the experts?" confirmation.
const consultForcedNote = "\n\n## 本条消息已开启专家会诊\n" +
	"用户在输入框手动开启了「会诊」。如果缺少会明显影响判断的关键信息（比如年龄/月龄、具体表现、持续多久），先简短追问 1–3 个问题，不要调用会诊；" +
	"信息足够时，不用再征求同意，直接调用 consult_experts，把对话中所有相关事实整理进 case，然后按工具结果里的要求汇总回答。" +
	"如果只是闲聊或简单事实问题，直接正常回答即可。"

func (s *Service) buildConsultSkill() skills.Definition {
	content := strings.TrimSpace(`你是这次咨询的主治负责人：自己不急着下结论，而是请几位来自不同厂商的顶级模型从不同角度独立出意见，再由你汇总出最靠谱的方案。

使用规则：
1. **先征得同意**：会诊大约多花半分钟到一分钟。调用前先用一句话问用户“要不要请几位专家一起看看？”，用户同意或本来就明确要求时再调用；用户拒绝就正常回答。
2. **先补齐关键信息**：缺少会明显影响判断的信息（年龄/月龄、具体表现、持续多久、已经做过什么）时，先追问 1–3 个最关键的问题。
3. **case 要自包含**：专家看不到对话和记忆，把所有相关事实写进 case；用「孩子」「家长」代替真实姓名，不写和问题无关的隐私。
4. **按工具结果里的结构汇总**：结论、分歧（如有）、现在就能做的事、什么情况要找专业人士。不要把各家意见简单拼接。
5. 回答里不要提 skill、tool、consult_experts 等内部名称，可以说“几位专家”或直接说模型名。`)

	return skills.Definition{
		Key:          skillKeyConsult,
		Title:        "专家会诊",
		Description:  "请多家顶级模型分别从客观评估、风险把关、行动方案角度独立出意见，再由你汇总成平衡、可执行的方案。",
		WhenToUse:    "用户问孩子发育与养育、身体或心理健康、教育升学选择、大额财务、法律纠纷、重大家庭决定等需要慎重、单一模型容易偏颇的问题时；闲聊、简单事实查询不要用。",
		LeaseSummary: "「专家会诊 (consult)」已解锁，用户同意后可调用 consult_experts 请多位专家会诊。",
		ToolHints: []skills.ToolHint{
			{Name: consultExpertsTool.Name, Brief: "把整理好的情况并行发给多位专家，取回意见后由你汇总"},
		},
		Tools:   []llm.Tool{consultExpertsTool},
		Content: content,
		Available: func(ctx skills.Context) bool {
			return !ctx.Private
		},
	}
}
