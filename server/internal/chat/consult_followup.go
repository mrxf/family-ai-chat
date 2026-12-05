package chat

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"sync"
	"time"

	"nuan/internal/llm"
)

// 交叉质询：第一轮各自独立作答，避免互相带偏；只有主治认定存在实质分歧时，
// 才把分歧点和对方理由发回给相关专家各回应一次，再汇总。没分歧的会诊不多花一分钱。

const consultMaxDisagreementRunes = 800

var consultFollowupTool = func() llm.Tool {
	return llm.Tool{
		Name: "consult_followup",
		Description: "交叉质询（每次会诊最多一次）：当专家意见存在会影响结论的实质分歧时，把分歧点发回给相关专家，" +
			"让他们看到其他专家的意见后各自回应、可以修正立场。只是措辞或侧重点不同就不要调用，直接汇总。",
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"disagreement": map[string]any{
					"type":        "string",
					"description": "分歧点：各方的结论和关键理由，以及你希望他们回应的具体问题，一到三句话。",
				},
				"experts": map[string]any{
					"type":        "array",
					"description": "需要回应的专家模型名（与会诊结果标题一致），至少两位；不填则请所有给出意见的专家回应。",
					"items":       map[string]any{"type": "string"},
				},
			},
			"required":             []string{"disagreement"},
			"additionalProperties": false,
		},
	}
}()

// consultSession is what a cross-review round needs from the first round of the same turn.
type consultSession struct {
	cardID, caseText, question string
	panel                      []consultExpert
	opinions                   []consultOpinion
	followedUp                 bool
}

const consultCrossReviewHint = `---
如果上面的意见在**会影响结论或建议的关键问题**上互相矛盾（例如一方认为正常、一方建议尽快就医；或建议的做法互相冲突），先调用 consult_followup，把分歧点发回给相关专家各回应一次，再汇总；只是措辞、侧重点或详略不同，不要调用，直接按下面的要求汇总。
`

const consultFollowupAsk = `## 主治指出的分歧
%s

请只针对这个分歧回应，300 字以内，不要重复第一轮的内容：
1. 对方的关键理由，你同意哪里、不同意哪里，为什么；
2. 你现在的最终立场（可以修正，修正不丢人）；
3. 在什么情况下你会改变判断。
结尾单独一行写「立场：维持 / 部分修正 / 改变」。`

// consultCrossReview reports whether the admin allows a second round; on unless explicitly switched off.
func (s *Service) consultCrossReview(ctx context.Context) bool {
	v, _ := s.Store.GetSetting(ctx, SettingConsultCrossReview)
	return strings.TrimSpace(v) != "0"
}

func (s *Service) execConsultFollowup(ctx context.Context, t *toolTurn, rawArgs string) string {
	sess := t.consult
	if sess == nil {
		return "这一轮还没有进行专家会诊，无法交叉质询。"
	}
	if sess.followedUp {
		return "本次会诊已经交叉质询过一次了，请直接汇总回答。"
	}
	var args struct {
		Disagreement string   `json:"disagreement"`
		Experts      []string `json:"experts"`
	}
	_ = json.Unmarshal([]byte(rawArgs), &args)
	args.Disagreement = clip(strings.TrimSpace(args.Disagreement), consultMaxDisagreementRunes)
	if args.Disagreement == "" {
		return "参数错误：请写明 disagreement（分歧点和希望专家回应的问题）。"
	}
	targets := pickFollowupTargets(sess.opinions, args.Experts)
	if len(targets) < 2 {
		return "需要至少两位给出过意见的专家才能交叉质询，请直接汇总回答。"
	}
	sess.followedUp = true

	stepIdx := make([]int, len(targets))
	for k, i := range targets {
		stepIdx[k] = t.run.startStep("consult", "请"+sess.panel[i].Model.DisplayName+"回应分歧", "")
	}
	t.run.setActivity(fmt.Sprintf("正在请 %d 位专家回应分歧…", len(targets)))
	var wg sync.WaitGroup
	var mu sync.Mutex
	for k, i := range targets {
		wg.Add(1)
		go func() {
			defer wg.Done()
			e := sess.panel[i]
			text, cost, err := s.askConsultExpert(ctx, e, followupPrompt(sess, i, args.Disagreement))
			mu.Lock()
			defer mu.Unlock()
			t.cost += cost
			if err != nil {
				s.Log.Warn("consult follow-up failed", "message_id", t.asstID, "model", e.Model.UpstreamModel, "err", err)
				sess.opinions[i].RebuttalStatus = "error"
				t.run.finishStep(stepIdx[k], "error", e.Model.DisplayName+"没能回应", "")
				return
			}
			sess.opinions[i].Rebuttal, sess.opinions[i].RebuttalStatus = clip(text, consultMaxOpinionRunes), "done"
			t.run.finishStep(stepIdx[k], "done", e.Model.DisplayName+"已回应分歧", "")
		}()
	}
	wg.Wait()
	t.run.setActivity("")
	if ctx.Err() != nil {
		return "用户停止了会诊。"
	}
	s.updateConsultCard(t, sess, args.Disagreement)
	t.postActivity = "主治正在汇总专家意见…"

	var b strings.Builder
	answered := 0
	fmt.Fprintf(&b, "## 第二轮：针对分歧的回应\n分歧点：%s\n\n", args.Disagreement)
	for _, i := range targets {
		op := sess.opinions[i]
		if op.RebuttalStatus != "done" {
			fmt.Fprintf(&b, "### %s（%s）\n（这位专家没能回应）\n\n", op.Model, op.Role)
			continue
		}
		answered++
		fmt.Fprintf(&b, "### %s（%s）\n%s\n\n", op.Model, op.Role, op.Rebuttal)
	}
	if answered == 0 {
		b.WriteString("（第二轮没有专家回应，请按第一轮意见自行裁决。）\n\n")
	}
	b.WriteString(consultSynthesisGuide)
	return b.String()
}

// pickFollowupTargets maps the lead's names onto answered panelists; unknown names are ignored,
// and too few matches fall back to everyone who answered so a sloppy call still works.
func pickFollowupTargets(opinions []consultOpinion, names []string) []int {
	var answered, picked []int
	for i, op := range opinions {
		if op.Status == "done" {
			answered = append(answered, i)
		}
	}
	seen := map[int]bool{}
	for _, n := range names {
		n = strings.ToLower(strings.TrimSpace(n))
		if n == "" {
			continue
		}
		for _, i := range answered {
			m := strings.ToLower(opinions[i].Model)
			if !seen[i] && (m == n || strings.Contains(m, n) || strings.Contains(n, m)) {
				seen[i] = true
				picked = append(picked, i)
				break
			}
		}
	}
	if len(picked) < 2 {
		return answered
	}
	return picked
}

func followupPrompt(sess *consultSession, self int, disagreement string) string {
	var b strings.Builder
	fmt.Fprintf(&b, "## 情况说明\n%s\n\n## 家人想知道\n%s\n\n## 你第一轮的意见\n%s\n\n## 其他专家的意见\n", sess.caseText, sess.question, sess.opinions[self].Opinion)
	for i, op := range sess.opinions {
		if i == self || op.Status != "done" {
			continue
		}
		fmt.Fprintf(&b, "### %s（%s）\n%s\n\n", op.Model, op.Role, op.Opinion)
	}
	fmt.Fprintf(&b, consultFollowupAsk, disagreement)
	return b.String()
}

func (s *Service) updateConsultCard(t *toolTurn, sess *consultSession, disagreement string) {
	if sess.cardID == "" {
		return
	}
	raw, err := json.Marshal(consultCardData{Question: sess.question, Disagreement: disagreement, Experts: sess.opinions})
	if err != nil || !t.run.UpdateComponent(sess.cardID, raw, nil) {
		return
	}
	pctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := s.Store.SetComponents(pctx, t.asstID, t.run.Snapshot().Components); err != nil {
		s.Log.Error("save consult card", "message_id", t.asstID, "err", err)
	}
}
