package main

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
)

func TestDeviceOwnershipAndRegistrationLifecycle(t *testing.T) {
	db, err := openDatabase(filepath.Join(t.TempDir(), "cloud.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	pool, err := db.DB()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { pool.Close() })
	app := newApp(db)

	request := func(method, path, token, payload string, want int, result any) {
		t.Helper()
		req := httptest.NewRequest(method, path, strings.NewReader(payload))
		if payload != "" {
			req.Header.Set("Content-Type", "application/json")
		}
		if token != "" {
			req.Header.Set("Authorization", "Bearer "+token)
		}
		resp, err := app.Test(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		if resp.StatusCode != want {
			body, _ := io.ReadAll(resp.Body)
			t.Fatalf("%s %s returned %d, want %d: %s", method, path, resp.StatusCode, want, body)
		}
		if result != nil {
			if err := json.NewDecoder(resp.Body).Decode(result); err != nil {
				t.Fatal(err)
			}
		}
	}
	const api = "/api/v1"
	newAccount := func(username string) string {
		t.Helper()
		payload := `{"username":"` + username + `","password":"testing-password"}`
		request("POST", api+"/accounts", "", payload, 201, nil)
		var login struct {
			Token string `json:"access_token"`
		}
		request("POST", api+"/sessions", "", payload, 201, &login)
		return login.Token
	}
	owner := newAccount("owner")
	other := newAccount("other")
	request("POST", api+"/accounts", "", `{"username":" OWNER ","password":"testing-password"}`, 409, nil)
	list := func(token string) []device {
		t.Helper()
		var result struct{ Devices []device }
		request("GET", api+"/devices", token, "", 200, &result)
		return result.Devices
	}

	installation := api + "/devices/installations/" + uuid.NewString()
	const payload = `{"name":"Test Mac","platform":"macos"}`
	var first, retry, otherDevice, reregistered device
	request("GET", api+"/devices", "", "", 401, nil)
	request("PUT", installation, owner, payload, 200, &first)
	request("PUT", installation, owner, `{"name":"Renamed Mac","platform":"macos"}`, 200, &retry)
	if !isUUIDv4(first.ID) || !validDeviceNumber(first.PublicID) || retry.PublicID != first.PublicID ||
		retry.ID != first.ID || !retry.CreatedAt.Equal(first.CreatedAt) || retry.Name != "Renamed Mac" {
		t.Fatalf("retry should update the existing device: first=%+v retry=%+v", first, retry)
	}
	namePath := api + "/devices/" + first.ID + "/name"
	request("PUT", namePath, other, `{"name":"Other Mac"}`, 404, nil)
	request("PUT", namePath, owner, `{"name":"  "}`, 400, nil)
	var renamed, preserved device
	request("PUT", namePath, owner, `{"name":"  Office Mac  "}`, 200, &renamed)
	if renamed.Name != "Office Mac" || renamed.ID != first.ID || renamed.PublicID != first.PublicID || renamed.InstallationID != first.InstallationID ||
		renamed.Platform != first.Platform || !renamed.CreatedAt.Equal(first.CreatedAt) || renamed.UpdatedAt.Before(retry.UpdatedAt) {
		t.Fatalf("rename must update the name and preserve registration identity: %+v", renamed)
	}
	request("PUT", installation, owner, `{"name":"System Name","platform":"macos","preserve_name":true}`, 200, &preserved)
	if preserved.ID != first.ID || preserved.Name != renamed.Name {
		t.Fatalf("sign-in must preserve an existing device name: %+v", preserved)
	}

	request("DELETE", api+"/devices/"+first.ID, other, "", 204, nil)
	request("DELETE", installation, other, "", 204, nil)
	if ownerDevices, otherDevices := list(owner), list(other); len(ownerDevices) != 1 || ownerDevices[0].ID != first.ID || len(otherDevices) != 0 {
		t.Fatalf("device registrations must be account-scoped: owner=%+v other=%+v", ownerDevices, otherDevices)
	}
	request("PUT", installation, other, payload, 200, &otherDevice)
	if otherDevice.ID == first.ID || otherDevice.PublicID == first.PublicID {
		t.Fatal("the same installation UUID must yield a separate registration for each account")
	}

	var viewerSession struct {
		Token string `json:"access_token"`
	}
	request("POST", api+"/sessions", "", `{"username":"owner","password":"testing-password"}`, 201, &viewerSession)
	var viewer device
	request("PUT", api+"/devices/installations/"+uuid.NewString(), viewerSession.Token,
		`{"name":"Viewer","platform":"android"}`, 200, &viewer)
	const signal = api + "/p2p"
	for _, binding := range []struct{ token, id string }{
		{owner, first.InstallationID}, {viewerSession.Token, viewer.InstallationID}, {other, otherDevice.InstallationID},
	} {
		request("PUT", signal+"/device", binding.token, `{"installation_id":"`+binding.id+`"}`, 200, nil)
	}
	request("PUT", signal+"/device", viewerSession.Token, `{"installation_id":"`+first.InstallationID+`"}`, 409, nil)
	request("PUT", signal+"/presence", viewerSession.Token, "", 403, nil)
	request("PUT", api+"/devices/installations/"+viewer.InstallationID, viewerSession.Token,
		`{"name":"Windows host","platform":"windows"}`, 200, &viewer)
	request("PUT", signal+"/presence", viewerSession.Token, "", 204, nil)
	request("DELETE", signal+"/presence", viewerSession.Token, "", 204, nil)
	request("PUT", signal+"/presence", owner, "", 204, nil)
	for _, record := range list(owner) {
		if !validDeviceNumber(record.PublicID) {
			t.Fatalf("list omitted the public ID for %s", record.ID)
		}
		if record.P2POnline != (record.ID == first.ID) || record.P2PAvailable != record.P2POnline {
			t.Fatalf("unexpected presence for %s", record.ID)
		}
	}
	secret := base64.RawURLEncoding.EncodeToString(make([]byte, 32))
	desc := fmt.Sprintf(`{"password":"%s","pin":"%s","candidates":[{"host":"127.0.0.1","port":12345}]}`, secret, secret)
	offer := fmt.Sprintf(`{"target_id":"%s","offer":%s}`, first.ID, desc)
	request("POST", signal+"/connections", other, offer, 404, nil)
	var invited invitation
	request("POST", signal+"/connections", viewerSession.Token, offer, 201, &invited)
	path := signal + "/connections/" + invited.ID
	request("GET", path, other, "", 404, nil)
	answer := `{"accept":true,"answer":` + desc + `}`
	request("PUT", path+"/answer", viewerSession.Token, answer, 404, nil)
	request("PUT", path+"/answer", owner, answer, 200, nil)
	request("PUT", path+"/consume", owner, "", 204, nil)
	request("PUT", path+"/consume", owner, "", 409, nil)

	publicOffer := fmt.Sprintf(`{"target_public_id":"%s","offer":%s}`, first.PublicID, desc)
	request("POST", signal+"/connections", other, publicOffer, 404, nil)
	const assistedPresence = `{"allow_assistance":true}`
	request("PUT", signal+"/presence", owner, assistedPresence, 204, nil)
	request("POST", signal+"/connections", owner, publicOffer, 400, nil)
	request("POST", signal+"/connections", other, offer, 404, nil)
	request("POST", signal+"/connections", other, publicOffer, 201, &invited)
	if !invited.RequiresCode || invited.Target != first.ID || invited.Source != otherDevice.ID {
		t.Fatalf("public offer did not declare code-protected assistance: %+v", invited)
	}
	path = signal + "/connections/" + invited.ID
	request("GET", path, viewerSession.Token, "", 404, nil)
	var pending struct{ Connections []invitation }
	request("GET", signal+"/connections", owner, "", 200, &pending)
	if len(pending.Connections) != 0 {
		t.Fatal("legacy host poll exposed an assistance invitation")
	}
	request("GET", signal+"/connections?include_assistance=true", owner, "", 200, &pending)
	if len(pending.Connections) != 1 || pending.Connections[0].ID != invited.ID {
		t.Fatal("opted-in host poll omitted the assistance invitation")
	}
	request("PUT", path+"/answer", owner, answer, 400, nil)
	assistedAnswer := `{"accept":true,"requires_code":true,"answer":` + desc + `}`
	request("PUT", path+"/answer", owner, assistedAnswer, 200, nil)
	request("PUT", path+"/consume", other, "", 404, nil)
	request("PUT", path+"/consume", owner, "", 204, nil)
	request("POST", signal+"/connections", other, publicOffer, 201, &invited)
	path = signal + "/connections/" + invited.ID
	request("PUT", signal+"/presence", owner, "", 204, nil)
	request("GET", path, other, "", 404, nil)
	request("POST", signal+"/connections", other, publicOffer, 404, nil)
	request("PUT", signal+"/presence", owner, assistedPresence, 204, nil)
	request("GET", path, other, "", 404, nil)

	const sameAccountOnly = `{"allow_same_account":true,"allow_assistance":false}`
	const assistanceOnly = `{"allow_same_account":false,"allow_assistance":true}`
	var accountInvite invitation
	request("POST", signal+"/connections", viewerSession.Token, offer, 201, &accountInvite)
	accountPath := signal + "/connections/" + accountInvite.ID
	request("PUT", signal+"/presence", owner, sameAccountOnly, 204, nil)
	request("GET", accountPath, viewerSession.Token, "", 200, nil)
	request("POST", signal+"/connections", other, publicOffer, 404, nil)
	request("PUT", accountPath+"/answer", owner, answer, 200, nil)
	request("PUT", accountPath+"/consume", owner, "", 204, nil)

	request("POST", signal+"/connections", viewerSession.Token, offer, 201, &accountInvite)
	accountPath = signal + "/connections/" + accountInvite.ID
	request("PUT", signal+"/presence", owner, assistanceOnly, 204, nil)
	request("GET", accountPath, viewerSession.Token, "", 404, nil)
	request("POST", signal+"/connections", viewerSession.Token, offer, 404, nil)
	for _, record := range list(owner) {
		if record.ID == first.ID && (!record.P2POnline || record.P2PAvailable) {
			t.Fatalf("typed-ID host should be online with same-account access disabled: %+v", record)
		}
	}
	request("POST", signal+"/connections", other, publicOffer, 201, &invited)
	path = signal + "/connections/" + invited.ID
	request("PUT", signal+"/presence", owner, assistedPresence, 204, nil)
	request("GET", accountPath, viewerSession.Token, "", 404, nil)
	request("GET", path, other, "", 200, nil)
	request("DELETE", path, other, "", 204, nil)

	request("POST", signal+"/connections", viewerSession.Token, offer, 201, &invited)
	path = signal + "/connections/" + invited.ID
	request("DELETE", signal+"/presence", owner, "", 204, nil)
	request("GET", path, viewerSession.Token, "", 404, nil)
	request("PUT", signal+"/presence", owner, "", 204, nil)
	request("DELETE", api+"/devices/"+viewer.ID, viewerSession.Token, "", 204, nil)
	request("POST", signal+"/connections", viewerSession.Token, offer, 404, nil)

	request("DELETE", installation, owner, "", 204, nil)
	request("DELETE", installation, owner, "", 204, nil)
	if result := list(owner); result == nil || len(result) != 0 {
		t.Fatalf("expected an empty JSON device array, got %#v", result)
	}
	request("PUT", installation, owner, payload, 200, &reregistered)
	if reregistered.ID == first.ID || reregistered.PublicID != first.PublicID {
		t.Fatal("a new registration after deletion must get a new UUID and retain its public ID")
	}
	request("DELETE", api+"/devices/"+reregistered.ID, owner, "", 204, nil)
	if len(list(owner)) != 0 || len(list(other)) != 1 {
		t.Fatal("deletion by device ID must remove only the matching account's device")
	}
	request("DELETE", api+"/sessions/current", owner, "", 204, nil)
	request("GET", api+"/account", owner, "", 401, nil)
	if err := db.Model(&session{}).Where("token_hash = ?", tokenHash(other)).
		Update("expires_at", time.Now().UTC().Add(-time.Minute)).Error; err != nil {
		t.Fatal(err)
	}
	request("GET", api+"/account", other, "", 401, nil)
	request("GET", "/", "", "", 200, nil)
	request("GET", "/app.js", "", "", 200, nil)
	request("GET", "/app.css", "", "", 200, nil)
}

func TestDeviceNumberBackfillSurvivesDatabaseReopen(t *testing.T) {
	path := filepath.Join(t.TempDir(), "cloud.sqlite")
	db, err := openDatabase(path)
	if err != nil {
		t.Fatal(err)
	}
	legacy := device{ID: uuid.NewString(), InstallationID: uuid.NewString(), Name: "Existing Mac", Platform: "macos",
		Account: &account{Username: "existing", PasswordHash: []byte("unused")}}
	if err := db.Create(&legacy).Error; err != nil {
		t.Fatal(err)
	}
	if err := db.Migrator().DropTable(&deviceNumber{}); err != nil {
		t.Fatal(err)
	}
	pool, _ := db.DB()
	if err := pool.Close(); err != nil {
		t.Fatal(err)
	}

	var assigned string
	for range 2 {
		db, err = openDatabase(path)
		if err != nil {
			t.Fatal(err)
		}
		var record device
		if err := devicesWithNumber(db).First(&record, "devices.id = ?", legacy.ID).Error; err != nil {
			t.Fatal(err)
		}
		if !validDeviceNumber(record.PublicID) || (assigned != "" && assigned != record.PublicID) {
			t.Fatalf("expected a stable backfilled ID, got %q after %q", record.PublicID, assigned)
		}
		assigned = record.PublicID
		pool, _ = db.DB()
		if err := pool.Close(); err != nil {
			t.Fatal(err)
		}
	}
}
