package api

import (
	"testing"

	"nuan/internal/chat"
	"nuan/internal/store"
)

func TestAdminConsultSettingsValidation(t *testing.T) {
	f := newAPIFixture(t)
	f.asAdmin()
	second := &store.Model{ID: "second", ProviderID: f.model.ProviderID, UpstreamModel: "fake-2", DisplayName: "fake 2", Kind: store.KindChat, Enabled: true}
	if err := f.st.UpsertModel(t.Context(), second); err != nil {
		t.Fatal(err)
	}

	settings := map[string]string{}
	f.json("GET", "/api/admin/settings", nil, 200, &settings)
	if settings[chat.SettingConsultDailyLimit] != "20" || settings[chat.SettingConsultExpertModels] != "" || settings[chat.SettingConsultCrossReview] != "1" {
		t.Fatalf("defaults: %v", settings)
	}

	f.json("PUT", "/api/admin/settings", map[string]string{chat.SettingConsultDailyLimit: "-1"}, 400, nil)
	f.json("PUT", "/api/admin/settings", map[string]string{chat.SettingConsultExpertModels: f.model.ID}, 400, nil)
	f.json("PUT", "/api/admin/settings", map[string]string{chat.SettingConsultExpertModels: f.model.ID + ",missing"}, 400, nil)
	f.json("PUT", "/api/admin/settings", map[string]string{chat.SettingConsultLeadModel: "missing"}, 400, nil)

	f.json("PUT", "/api/admin/settings", map[string]string{
		chat.SettingConsultDailyLimit:   "0",
		chat.SettingConsultExpertModels: " " + f.model.ID + ", second ,second",
		chat.SettingConsultLeadModel:    second.ID,
	}, 200, &settings)
	if settings[chat.SettingConsultDailyLimit] != "0" || settings[chat.SettingConsultExpertModels] != f.model.ID+",second" || settings[chat.SettingConsultLeadModel] != "second" {
		t.Fatalf("saved: %v", settings)
	}

	f.json("PUT", "/api/admin/settings", map[string]string{chat.SettingConsultCrossReview: "maybe"}, 400, nil)
	f.json("PUT", "/api/admin/settings", map[string]string{chat.SettingConsultCrossReview: "0"}, 200, &settings)
	if settings[chat.SettingConsultCrossReview] != "0" {
		t.Fatalf("cross review off: %v", settings)
	}

	// Clearing the list returns to automatic picking.
	f.json("PUT", "/api/admin/settings", map[string]string{chat.SettingConsultExpertModels: ""}, 200, &settings)
	if settings[chat.SettingConsultExpertModels] != "" {
		t.Fatalf("cleared: %v", settings)
	}
}
