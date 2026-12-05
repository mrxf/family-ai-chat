package api

import (
	"context"
	"fmt"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/go-chi/chi/v5"

	"nuan/internal/auth"
	"nuan/internal/chat"
	"nuan/internal/store"
)

// ---- users ----

var usernameRe = regexp.MustCompile(`^[A-Za-z0-9_.\-\p{Han}]{2,32}$`)

func (s *Server) adminListUsers(w http.ResponseWriter, r *http.Request) {
	us, err := s.Store.ListUsers(r.Context())
	if err != nil {
		s.writeStoreErr(w, r, err)
		return
	}
	writeJSON(w, 200, us)
}

func (s *Server) adminCreateUser(w http.ResponseWriter, r *http.Request) {
	var in struct {
		Username    string `json:"username"`
		Password    string `json:"password"`
		DisplayName string `json:"display_name"`
		Avatar      string `json:"avatar"`
		Role        string `json:"role"`
	}
	if !decode(w, r, &in) {
		return
	}
	in.Username = strings.TrimSpace(in.Username)
	if !usernameRe.MatchString(in.Username) {
		writeErr(w, 400, "bad_username", "用户名需要 2–32 位，可以用字母、数字、汉字")
		return
	}
	if len(in.Password) < 6 {
		writeErr(w, 400, "weak_password", "密码至少 6 位")
		return
	}
	if in.Role != "admin" {
		in.Role = "member"
	}
	if strings.TrimSpace(in.DisplayName) == "" {
		in.DisplayName = in.Username
	}
	h, err := auth.HashPassword(in.Password)
	if err != nil {
		s.writeStoreErr(w, r, err)
		return
	}
	u := &store.User{Username: in.Username, DisplayName: strings.TrimSpace(in.DisplayName), Avatar: in.Avatar, Role: in.Role, PasswordHash: h}
	if err := s.Store.CreateUser(r.Context(), u); err != nil {
		s.writeStoreErr(w, r, err)
		return
	}
	writeJSON(w, 201, u)
}

func (s *Server) adminUpdateUser(w http.ResponseWriter, r *http.Request) {
	id := chi.URLParam(r, "id")
	var in struct {
		DisplayName *string `json:"display_name"`
		Avatar      *string `json:"avatar"`
		Role        *string `json:"role"`
		Password    string  `json:"password"`
		Disabled    *bool   `json:"disabled"`
	}
	if !decode(w, r, &in) {
		return
	}
	me := currentUser(r)
	if id == me.ID && ((in.Role != nil && *in.Role != "admin") || (in.Disabled != nil && *in.Disabled)) {
		writeErr(w, 400, "self", "不能取消自己的管理员权限或停用自己")
		return
	}
	p := store.UserPatch{DisplayName: in.DisplayName, Avatar: in.Avatar, Disabled: in.Disabled}
	if in.Role != nil {
		if *in.Role != "admin" && *in.Role != "member" {
			writeErr(w, 400, "bad_role", "角色不正确")
			return
		}
		p.Role = in.Role
	}
	if in.Password != "" {
		if len(in.Password) < 6 {
			writeErr(w, 400, "weak_password", "密码至少 6 位")
			return
		}
		h, err := auth.HashPassword(in.Password)
		if err != nil {
			s.writeStoreErr(w, r, err)
			return
		}
		p.PasswordHash = &h
	}
	u, err := s.Store.UpdateUser(r.Context(), id, p)
	if err != nil {
		s.writeStoreErr(w, r, err)
		return
	}
	if in.Password != "" || (in.Disabled != nil && *in.Disabled) {
		_ = s.Store.DeleteUserSessions(r.Context(), id)
	}
	writeJSON(w, 200, u)
}

func (s *Server) adminDeleteUser(w http.ResponseWriter, r *http.Request) {
	id := chi.URLParam(r, "id")
	if id == currentUser(r).ID {
		writeErr(w, 400, "self", "不能删除自己")
		return
	}
	if err := s.Store.DeleteUser(r.Context(), id); err != nil {
		s.writeStoreErr(w, r, err)
		return
	}
	writeJSON(w, 200, map[string]any{"ok": true})
}

// ---- settings & usage ----

var settingKeys = []string{
	"auto_enabled", "auto_model_id", "auto_router_kind", "auto_dynamic",
	"default_model_id", "fallback_model_id", "title_model_id",
	"image_model_id", "image_daily_limit", "memory_model_id", "embedding_model_id",
	chat.SettingConsultLeadModel, chat.SettingConsultExpertModels, chat.SettingConsultDailyLimit, chat.SettingConsultCrossReview,
}

func normalizeBoolSetting(v string) (string, bool) {
	switch strings.ToLower(strings.TrimSpace(v)) {
	case "", "0", "false":
		return "", true
	case "1", "true":
		return "1", true
	default:
		return "", false
	}
}

func (s *Server) adminGetSettings(w http.ResponseWriter, r *http.Request) {
	out := map[string]string{}
	for _, k := range settingKeys {
		v, _ := s.Store.GetSetting(r.Context(), k)
		out[k] = v
	}
	if out[chat.SettingAutoRouterKind] == "" {
		out[chat.SettingAutoRouterKind] = chat.RouterKindLLM
	}
	if out[chat.SettingConsultCrossReview] != "0" {
		out[chat.SettingConsultCrossReview] = "1"
	}
	if out[chat.SettingConsultDailyLimit] == "" {
		out[chat.SettingConsultDailyLimit] = strconv.Itoa(chat.ConsultDefaultDailyCap)
	}
	if st, err := s.Store.MemoryStats(r.Context(), out["embedding_model_id"]); err == nil {
		out["memory_active_count"] = strconv.Itoa(st.Active)
		out["memory_embedded_count"] = strconv.Itoa(st.Embedded)
		out["memory_keywords_pending"] = strconv.Itoa(st.PendingKeywords)
	}
	writeJSON(w, 200, out)
}

func (s *Server) adminPutSettings(w http.ResponseWriter, r *http.Request) {
	var in map[string]string
	if !decode(w, r, &in) {
		return
	}
	ctx := r.Context()
	merged := map[string]string{}
	for _, k := range settingKeys {
		merged[k], _ = s.Store.GetSetting(ctx, k)
	}

	updates := map[string]string{}
	for _, k := range settingKeys {
		v, ok := in[k]
		if !ok {
			continue
		}
		v = strings.TrimSpace(v)
		switch k {
		case chat.SettingAutoEnabled, chat.SettingAutoDynamic:
			norm, valid := normalizeBoolSetting(v)
			if !valid {
				writeErr(w, 400, "bad_setting", "开关参数不正确")
				return
			}
			v = norm
		case chat.SettingAutoRouterKind:
			switch strings.ToLower(v) {
			case "", chat.RouterKindLLM:
				v = chat.RouterKindLLM
			case chat.RouterKindJEV:
				writeErr(w, 400, "router_unavailable", "JEV 专用路由模型暂未接入，当前请使用大语言模型判断")
				return
			default:
				writeErr(w, 400, "bad_setting", "不支持的路由判断类型")
				return
			}
		case "image_daily_limit":
			// Pictures per person per day; empty or 0 = no limit.
			if n, err := strconv.Atoi(v); v != "" && (err != nil || n < 0 || n > 10000) {
				writeErr(w, 400, "bad_limit", "每天的张数要填 0 到 10000 之间的整数（0 表示不限）")
				return
			} else if n == 0 {
				v = ""
			}
		case chat.SettingConsultDailyLimit:
			// Unlike pictures, 0 is stored explicitly: empty means the built-in default, not "no limit".
			if n, err := strconv.Atoi(v); err != nil || n < 0 || n > 10000 {
				writeErr(w, 400, "bad_limit", "每天的会诊次数要填 0 到 10000 之间的整数（0 表示不限）")
				return
			} else {
				v = strconv.Itoa(n)
			}
		case chat.SettingConsultCrossReview:
			// Stored explicitly as "1"/"0" because unset means on, unlike the other switches.
			norm, valid := normalizeBoolSetting(v)
			if !valid {
				writeErr(w, 400, "bad_setting", "开关参数不正确")
				return
			}
			v = "0"
			if norm == "1" {
				v = "1"
			}
		case chat.SettingConsultExpertModels:
			ids := chat.ParseConsultExpertIDs(v)
			if len(ids) > 0 && (len(ids) < chat.ConsultMinExperts || len(ids) > chat.ConsultMaxExperts) {
				writeErr(w, 400, "bad_experts", fmt.Sprintf("会诊专家要选 %d 到 %d 个模型（不选则自动挑选）", chat.ConsultMinExperts, chat.ConsultMaxExperts))
				return
			}
			for _, id := range ids {
				m, err := s.Store.GetModel(ctx, id)
				if err != nil || m.Kind != store.KindChat {
					writeErr(w, 400, "bad_model", "会诊专家只能选聊天模型")
					return
				}
			}
			v = strings.Join(ids, ",")
		case "default_model_id":
			if v == "" {
				writeErr(w, 400, "bad_model", "全家默认模型不能为空")
				return
			}
			if v != chat.AutoModelID {
				m, err := s.Store.GetModel(ctx, v)
				if err != nil {
					writeErr(w, 400, "bad_model", "模型不存在")
					return
				}
				if m.Kind != store.KindChat {
					writeErr(w, 400, "bad_model", "这里不能选这种模型（画图模型和聊天模型不能混用）")
					return
				}
			}
		default:
			if v != "" {
				m, err := s.Store.GetModel(ctx, v)
				if err != nil {
					writeErr(w, 400, "bad_model", "模型不存在")
					return
				}
				want := store.KindChat
				if k == "image_model_id" {
					want = store.KindImage
				}
				if k == "embedding_model_id" {
					want = store.KindEmbedding
				}
				if m.Kind != want {
					writeErr(w, 400, "bad_model", "这里不能选这种模型（画图模型和聊天模型不能混用）")
					return
				}
			}
		}
		updates[k] = v
		merged[k] = v
	}

	if merged[chat.SettingAutoEnabled] == "1" && merged[chat.SettingAutoModelID] == "" {
		writeErr(w, 400, "bad_model", "开启 Auto 模式需要先选择一个判断模型")
		return
	}
	if _, settingDefault := updates["default_model_id"]; settingDefault && merged["default_model_id"] == chat.AutoModelID && merged[chat.SettingAutoEnabled] != "1" {
		writeErr(w, 400, "bad_model", "请先开启 Auto 模式，再将默认模型设为自动选择")
		return
	}

	for _, k := range settingKeys {
		v, ok := updates[k]
		if !ok {
			continue
		}
		if err := s.Store.SetSetting(ctx, k, v); err != nil {
			s.writeStoreErr(w, r, err)
			return
		}
		if k == "embedding_model_id" && v != "" && s.Chat.Memory != nil {
			go s.Chat.Memory.DrainEmbeddings(context.WithoutCancel(ctx))
		}
	}
	s.repairSettings(r)
	s.adminGetSettings(w, r)
}

func (s *Server) adminUsage(w http.ResponseWriter, r *http.Request) {
	days, _ := strconv.Atoi(r.URL.Query().Get("days"))
	if days <= 0 || days > 366 {
		days = 30
	}
	since := time.Now().AddDate(0, 0, -days).UnixMilli()
	rows, err := s.Store.UsageSince(r.Context(), since)
	if err != nil {
		s.writeStoreErr(w, r, err)
		return
	}
	models, err := s.Store.ModelUsageSince(r.Context(), since)
	if err != nil {
		s.writeStoreErr(w, r, err)
		return
	}
	total := store.UsageRow{}
	for _, u := range rows {
		total.Messages += u.Messages
		total.PromptTokens += u.PromptTokens
		total.CompletionTokens += u.CompletionTokens
		total.Cost += u.Cost
	}
	writeJSON(w, 200, map[string]any{"days": days, "items": rows, "models": models, "total": total})
}
