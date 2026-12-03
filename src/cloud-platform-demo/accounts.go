package main

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"regexp"
	"strings"
	"time"

	"github.com/gofiber/fiber/v3"
	"golang.org/x/crypto/bcrypt"
	"gorm.io/gorm"
)

const sessionLifetime = 24 * time.Hour

var usernamePattern = regexp.MustCompile(`^[a-z0-9][a-z0-9_.-]{2,31}$`)

type account struct {
	ID           uint   `gorm:"primaryKey" json:"-"`
	Username     string `gorm:"uniqueIndex;not null" json:"username"`
	PasswordHash []byte `gorm:"not null" json:"-"`
}

type session struct {
	TokenHash string    `gorm:"primaryKey"`
	AccountID uint      `gorm:"not null;index"`
	DeviceID  string    `json:"-"`
	Account   account   `gorm:"constraint:OnDelete:CASCADE"`
	ExpiresAt time.Time `gorm:"not null;index"`
}

type credentials struct {
	Username string `json:"username"`
	Password string `json:"password"`
}

func readCredentials(c fiber.Ctx) (credentials, error) {
	var input credentials
	if err := readJSON(c, &input); err != nil {
		return input, err
	}
	input.Username = strings.ToLower(strings.TrimSpace(input.Username))
	if !usernamePattern.MatchString(input.Username) || len(input.Password) < 8 || len(input.Password) > 72 {
		return input, apiError{400, "invalid_credentials_format", "Use a 3–32 character username and an 8–72 byte password."}
	}
	return input, nil
}

func (s server) createAccount(c fiber.Ctx) error {
	input, err := readCredentials(c)
	if err != nil {
		return err
	}
	hash, err := bcrypt.GenerateFromPassword([]byte(input.Password), bcrypt.DefaultCost)
	if err != nil {
		return err
	}
	created := account{Username: input.Username, PasswordHash: hash}
	err = s.db.Create(&created).Error
	if errors.Is(err, gorm.ErrDuplicatedKey) {
		return apiError{409, "username_taken", "This username is already registered."}
	}
	if err != nil {
		return err
	}
	return c.Status(201).JSON(created)
}

func (s server) login(c fiber.Ctx) error {
	input, err := readCredentials(c)
	if err != nil {
		return err
	}
	var owner account
	err = s.db.First(&owner, "username = ?", input.Username).Error
	if err != nil && !errors.Is(err, gorm.ErrRecordNotFound) {
		return err
	}
	if err != nil || bcrypt.CompareHashAndPassword(owner.PasswordHash, []byte(input.Password)) != nil {
		return apiError{401, "invalid_credentials", "The username or password is incorrect."}
	}
	var secret [32]byte
	if _, err := rand.Read(secret[:]); err != nil {
		return err
	}
	token := base64.RawURLEncoding.EncodeToString(secret[:])
	now := time.Now().UTC()
	issued := session{TokenHash: tokenHash(token), AccountID: owner.ID, ExpiresAt: now.Add(sessionLifetime)}
	if err := s.db.Where("expires_at <= ?", now).Delete(&session{}).Error; err != nil {
		return err
	}
	if err := s.db.Create(&issued).Error; err != nil {
		return err
	}
	return c.Status(201).JSON(fiber.Map{
		"access_token": token, "token_type": "Bearer", "expires_at": issued.ExpiresAt, "account": owner,
	})
}

type sessionKey struct{}

func (s server) authenticate(c fiber.Ctx) error {
	scheme, token, _ := strings.Cut(c.Get(fiber.HeaderAuthorization), " ")
	if strings.EqualFold(scheme, "Bearer") && len(token) == base64.RawURLEncoding.EncodedLen(32) {
		var active session
		err := s.db.Preload("Account").First(&active,
			"token_hash = ? AND expires_at > ?", tokenHash(token), time.Now().UTC()).Error
		if err == nil {
			c.Locals(sessionKey{}, active)
			return c.Next()
		}
		if !errors.Is(err, gorm.ErrRecordNotFound) {
			return err
		}
	}
	c.Set(fiber.HeaderWWWAuthenticate, "Bearer")
	return apiError{401, "unauthorized", "Sign in with a valid access token."}
}

func (s server) currentAccount(c fiber.Ctx) error { return c.JSON(currentSession(c).Account) }

func (s server) logout(c fiber.Ctx) error {
	if err := s.db.Delete(&session{}, "token_hash = ?", currentSession(c).TokenHash).Error; err != nil {
		return err
	}
	return c.Status(204).Send(nil)
}

func currentSession(c fiber.Ctx) session { return c.Locals(sessionKey{}).(session) }

func tokenHash(token string) string {
	sum := sha256.Sum256([]byte(token))
	return hex.EncodeToString(sum[:])
}
