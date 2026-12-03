package main

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/netip"
	"sync"
	"time"

	"github.com/gofiber/fiber/v3"
	"github.com/google/uuid"
	"gorm.io/gorm"
)

const presenceLifetime = 30 * time.Second
const invitationLifetime = 30 * time.Second

type presence struct {
	token   string
	expires time.Time
	access  hostAccess
}
type hostAccess struct {
	SameAccount bool `json:"allow_same_account"`
	Assistance  bool `json:"allow_assistance"`
}

func (a hostAccess) permits(i *invitation) bool {
	if i.RequiresCode {
		return a.Assistance
	}
	return a.SameAccount
}

type invitation struct {
	ID                           string          `json:"id"`
	Source                       string          `json:"source_id"`
	Target                       string          `json:"target_id"`
	Expires                      time.Time       `json:"expires_at"`
	Offer                        json.RawMessage `json:"offer"`
	Answer                       json.RawMessage `json:"answer,omitempty"`
	State                        string          `json:"state"`
	RequiresCode                 bool            `json:"requires_code,omitempty"`
	sourceToken, targetToken     string
	sourceAccount, targetAccount uint
}
type rendezvous struct {
	mu      sync.Mutex
	online  map[string]presence
	invites map[string]*invitation
	stun    []string
	db      *gorm.DB
}

func mountP2P(api fiber.Router, s server, stun []string) *rendezvous {
	r := &rendezvous{online: make(map[string]presence), invites: make(map[string]*invitation), stun: stun, db: s.db}
	p := api.Group("/p2p", s.authenticate)
	p.Get("/config", func(c fiber.Ctx) error { return c.JSON(fiber.Map{"stun_urls": r.stun}) })
	p.Put("/device", r.bind)
	p.Put("/presence", r.announce)
	p.Delete("/presence", r.offline)
	p.Post("/connections", r.offer)
	p.Get("/connections", r.pending)
	p.Get("/connections/:id", r.get)
	p.Put("/connections/:id/answer", r.answer)
	p.Put("/connections/:id/consume", r.consume)
	p.Delete("/connections/:id", r.cancel)
	return r
}

func (r *rendezvous) bind(c fiber.Ctx) error {
	var input struct {
		Installation string `json:"installation_id"`
	}
	if err := readJSON(c, &input); err != nil {
		return err
	}
	active := currentSession(c)
	var d device
	err := r.db.First(&d, "account_id = ? AND installation_id = ?", active.AccountID, input.Installation).Error
	if errors.Is(err, gorm.ErrRecordNotFound) {
		return apiError{404, "not_found", "Device registration not found."}
	}
	if err != nil {
		return err
	}
	result := r.db.Model(&session{}).Where("token_hash = ? AND (device_id IS NULL OR device_id = '' OR device_id = ?)", active.TokenHash, d.ID).Update("device_id", d.ID)
	if result.Error != nil {
		return result.Error
	}
	if result.RowsAffected == 0 {
		return apiError{409, "device_already_bound", "This session has a different device registration."}
	}
	return c.JSON(fiber.Map{"device_id": d.ID})
}

func (r *rendezvous) live(token, id string, owner uint) bool {
	var count int64
	r.db.Model(&session{}).Joins("JOIN devices ON devices.id = sessions.device_id AND devices.account_id = sessions.account_id").
		Where("sessions.token_hash = ? AND sessions.device_id = ? AND sessions.account_id = ? AND sessions.expires_at > ?", token, id, owner, time.Now().UTC()).Count(&count)
	return count == 1
}

func (r *rendezvous) valid(i *invitation) bool {
	p := r.online[i.Target]
	return time.Now().Before(i.Expires) && time.Now().Before(p.expires) && p.token == i.targetToken &&
		p.access.permits(i) &&
		r.live(i.sourceToken, i.Source, i.sourceAccount) && r.live(i.targetToken, i.Target, i.targetAccount)
}

func (r *rendezvous) prune() {
	now := time.Now()
	for id, p := range r.online {
		if !now.Before(p.expires) {
			delete(r.online, id)
		}
	}
	for id, i := range r.invites {
		if !now.Before(i.Expires) || r.online[i.Target].token != i.targetToken {
			delete(r.invites, id)
		}
	}
}

func (r *rendezvous) announce(c fiber.Ctx) error {
	// An announcement from a legacy host opts in to same-account access.
	input := hostAccess{SameAccount: true}
	if len(c.Body()) > 0 {
		if err := readJSON(c, &input); err != nil {
			return err
		}
	}
	active := currentSession(c)
	var d device
	if active.DeviceID == "" || r.db.First(&d, "id = ? AND account_id = ? AND platform IN ?", active.DeviceID, active.AccountID, []string{"macos", "windows"}).Error != nil {
		return apiError{403, "host_unavailable", "A registered macOS or Windows host is required."}
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	r.prune()
	if !r.live(active.TokenHash, d.ID, active.AccountID) {
		return apiError{403, "host_unavailable", "Host registration is unavailable."}
	}
	if len(r.online) >= 4096 && r.online[d.ID].token == "" {
		return apiError{429, "p2p_capacity", "Online device limit reached."}
	}
	r.updatePresence(d.ID, presence{token: active.TokenHash, expires: time.Now().Add(presenceLifetime), access: input})
	return c.Status(204).Send(nil)
}

func (r *rendezvous) offline(c fiber.Ctx) error {
	active := currentSession(c)
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.online[active.DeviceID].token == active.TokenHash {
		r.updatePresence(active.DeviceID, presence{})
	}
	return c.Status(204).Send(nil)
}

func (r *rendezvous) updatePresence(targetID string, p presence) {
	if p.token == "" || (!p.access.SameAccount && !p.access.Assistance) {
		delete(r.online, targetID)
	} else {
		r.online[targetID] = p
	}
	for id, i := range r.invites {
		if i.Target == targetID && (p.token != i.targetToken || !p.access.permits(i)) {
			delete(r.invites, id)
		}
	}
}

func (r *rendezvous) status(d device) (online, sameAccountAvailable bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.online[d.ID]
	online = time.Now().Before(p.expires) && r.live(p.token, d.ID, d.AccountID)
	return online, online && p.access.SameAccount
}

func validDescription(raw json.RawMessage) bool {
	var d struct {
		Password   string
		Pin        string
		Candidates []struct {
			Host string
			Port uint16
		}
	}
	if len(raw) > 2000 || json.Unmarshal(raw, &d) != nil || !validSecret(d.Password) || len(d.Candidates) < 1 || len(d.Candidates) > 16 {
		return false
	}
	if d.Pin != "" && !validSecret(d.Pin) {
		return false
	}
	for _, item := range d.Candidates {
		ip, err := netip.ParseAddr(item.Host)
		if err != nil || !ip.Is4() || ip.IsUnspecified() || ip.IsMulticast() || ip.IsLinkLocalUnicast() || item.Port == 0 {
			return false
		}
	}
	return true
}

func validSecret(value string) bool {
	decoded, err := base64.RawURLEncoding.Strict().DecodeString(value)
	return err == nil && len(decoded) == 32 && len(value) == 43
}

func (r *rendezvous) offer(c fiber.Ctx) error {
	var input struct {
		Target       string          `json:"target_id"`
		PublicTarget string          `json:"target_public_id"`
		Offer        json.RawMessage `json:"offer"`
	}
	if err := readJSON(c, &input); err != nil {
		return err
	}
	assistance := input.PublicTarget != ""
	if !validDescription(input.Offer) || (assistance && (input.Target != "" || !validDeviceNumber(input.PublicTarget))) ||
		(!assistance && !isUUIDv4(input.Target)) {
		return apiError{400, "invalid_offer", "Invalid P2P offer."}
	}
	active := currentSession(c)
	if active.DeviceID == "" {
		return apiError{403, "device_not_bound", "Bind the local registration first."}
	}
	target, owner := input.Target, active.AccountID
	if assistance {
		var d device
		err := devicesWithNumber(r.db).First(&d, "device_numbers.public_id = ?", input.PublicTarget).Error
		if errors.Is(err, gorm.ErrRecordNotFound) {
			return hostUnavailable()
		}
		if err != nil {
			return err
		}
		target, owner = d.ID, d.AccountID
	}
	if active.DeviceID == target {
		return apiError{400, "invalid_target", "Cannot connect to this device itself."}
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	r.prune()
	p := r.online[target]
	i := &invitation{
		ID: uuid.NewString(), Source: active.DeviceID, Target: target, Expires: time.Now().UTC().Add(invitationLifetime),
		Offer: input.Offer, State: "pending", RequiresCode: assistance,
		sourceToken: active.TokenHash, targetToken: p.token, sourceAccount: active.AccountID, targetAccount: owner,
	}
	if !r.valid(i) {
		return hostUnavailable()
	}
	if len(r.invites) >= 4096 {
		return apiError{429, "p2p_capacity", "Invitation limit reached."}
	}
	for _, existing := range r.invites {
		if (existing.Source == i.Source || existing.Target == i.Target) && (existing.State == "pending" || existing.State == "accepted") && r.valid(existing) {
			return apiError{409, "p2p_busy", "A connection attempt is already in progress."}
		}
	}
	r.invites[i.ID] = i
	return c.Status(201).JSON(i)
}

func hostUnavailable() apiError {
	return apiError{404, "host_unavailable", "The host is unavailable."}
}

func (r *rendezvous) pending(c fiber.Ctx) error {
	active := currentSession(c)
	includeAssistance := c.Query("include_assistance") == "true"
	r.mu.Lock()
	defer r.mu.Unlock()
	r.prune()
	out := make([]*invitation, 0)
	for _, i := range r.invites {
		if i.targetToken == active.TokenHash && i.State == "pending" && (!i.RequiresCode || includeAssistance) && r.valid(i) {
			out = append(out, i)
		}
	}
	return c.JSON(fiber.Map{"connections": out})
}

func (r *rendezvous) lookup(c fiber.Ctx) (*invitation, error) {
	i := r.invites[c.Params("id")]
	token := currentSession(c).TokenHash
	if i == nil || (token != i.sourceToken && token != i.targetToken) || !r.valid(i) {
		return nil, apiError{404, "not_found", "Invitation unavailable."}
	}
	return i, nil
}
func (r *rendezvous) get(c fiber.Ctx) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	i, err := r.lookup(c)
	if err != nil {
		return err
	}
	return c.JSON(i)
}
func (r *rendezvous) answer(c fiber.Ctx) error {
	var input struct {
		Accept       bool            `json:"accept"`
		Answer       json.RawMessage `json:"answer"`
		RequiresCode bool            `json:"requires_code"`
	}
	if err := readJSON(c, &input); err != nil {
		return err
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	i, err := r.lookup(c)
	if err != nil {
		return err
	}
	if i.targetToken != currentSession(c).TokenHash {
		return apiError{404, "not_found", "Invitation unavailable."}
	}
	if i.State != "pending" {
		return apiError{409, "invalid_invitation_state", "Invitation has already been answered."}
	}
	if input.RequiresCode != i.RequiresCode {
		return apiError{400, "invalid_answer", "Answer must acknowledge the invitation authentication mode."}
	}
	if input.Accept {
		var host struct{ Pin string }
		if !validDescription(input.Answer) || json.Unmarshal(input.Answer, &host) != nil || !validSecret(host.Pin) {
			return apiError{400, "invalid_answer", "Invalid P2P answer."}
		}
		i.State = "accepted"
		i.Answer = input.Answer
	} else {
		i.State = "rejected"
	}
	return c.JSON(i)
}
func (r *rendezvous) cancel(c fiber.Ctx) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	i, err := r.lookup(c)
	if err != nil {
		return err
	}
	i.State = "cancelled"
	return c.Status(204).Send(nil)
}

func (r *rendezvous) consume(c fiber.Ctx) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	i, err := r.lookup(c)
	if err != nil {
		return err
	}
	if i.targetToken != currentSession(c).TokenHash {
		return apiError{404, "not_found", "Invitation unavailable."}
	}
	if i.State != "accepted" {
		return apiError{409, "invalid_invitation_state", "Invitation cannot be consumed."}
	}
	i.State = "consumed"
	return c.Status(204).Send(nil)
}
