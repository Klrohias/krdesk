package main

import (
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/gofiber/fiber/v3"
	"github.com/google/uuid"
	"gorm.io/gorm"
	"gorm.io/gorm/clause"
)

type device struct {
	ID             string    `gorm:"primaryKey" json:"id"`
	AccountID      uint      `gorm:"uniqueIndex:device_installation;not null" json:"-"`
	Account        *account  `gorm:"constraint:OnDelete:CASCADE" json:"-"`
	InstallationID string    `gorm:"uniqueIndex:device_installation;not null" json:"installation_id"`
	Name           string    `gorm:"not null" json:"name"`
	Platform       string    `gorm:"not null" json:"platform"`
	CreatedAt      time.Time `json:"created_at"`
	UpdatedAt      time.Time `json:"updated_at"`
	P2PAvailable   bool      `gorm:"-" json:"p2p_available"`
}

func (s server) listDevices(c fiber.Ctx) error {
	devices := make([]device, 0)
	if err := s.db.Where("account_id = ?", currentSession(c).AccountID).
		Order("created_at DESC, id ASC").Find(&devices).Error; err != nil {
		return err
	}
	for index := range devices {
		devices[index].P2PAvailable = s.peers.available(devices[index])
	}
	return c.JSON(fiber.Map{"devices": devices})
}

func (s server) registerDevice(c fiber.Ctx) error {
	installationID := c.Params("installationID")
	if !isUUIDv4(installationID) {
		return apiError{400, "invalid_installation_id", "Use a canonical UUIDv4 for the installation ID."}
	}
	var input struct {
		Name         string `json:"name"`
		Platform     string `json:"platform"`
		PreserveName bool   `json:"preserve_name"`
	}
	if err := readJSON(c, &input); err != nil {
		return err
	}
	name, err := deviceName(input.Name)
	if err != nil {
		return err
	}
	switch input.Platform {
	case "macos", "windows", "ios", "ipados", "android", "web", "other":
	default:
		return apiError{400, "invalid_platform", "Use one of the supported platform values."}
	}
	registration := device{
		ID: uuid.NewString(), AccountID: currentSession(c).AccountID,
		InstallationID: installationID, Name: name, Platform: input.Platform,
	}
	updates := []string{"platform", "updated_at"}
	if !input.PreserveName {
		updates = append(updates, "name")
	}
	var stored device
	err = s.db.Transaction(func(tx *gorm.DB) error {
		if err := tx.Clauses(clause.OnConflict{
			Columns:   []clause.Column{{Name: "account_id"}, {Name: "installation_id"}},
			DoUpdates: clause.AssignmentColumns(updates),
		}).Create(&registration).Error; err != nil {
			return err
		}
		return tx.First(&stored, "account_id = ? AND installation_id = ?", registration.AccountID, installationID).Error
	})
	if err != nil {
		return err
	}
	return c.JSON(stored)
}

func (s server) renameDevice(c fiber.Ctx) error {
	id := c.Params("deviceID")
	if !isUUIDv4(id) {
		return apiError{400, "invalid_device_id", "Use a canonical UUIDv4 for the device ID."}
	}
	var input struct {
		Name string `json:"name"`
	}
	if err := readJSON(c, &input); err != nil {
		return err
	}
	name, err := deviceName(input.Name)
	if err != nil {
		return err
	}
	var updated device
	result := s.db.Model(&updated).Clauses(clause.Returning{}).
		Where("account_id = ? AND id = ?", currentSession(c).AccountID, id).Update("name", name)
	if result.Error != nil {
		return result.Error
	}
	if result.RowsAffected == 0 {
		return apiError{404, "not_found", "The device does not exist."}
	}
	return c.JSON(updated)
}

func deviceName(input string) (string, error) {
	name := strings.TrimSpace(input)
	if name == "" || utf8.RuneCountInString(name) > 80 || strings.ContainsFunc(name, unicode.IsControl) {
		return "", apiError{400, "invalid_device_name", "Use 1–80 characters without control characters."}
	}
	return name, nil
}

func (s server) unregisterDevice(c fiber.Ctx) error {
	installationID := c.Params("installationID")
	if !isUUIDv4(installationID) {
		return apiError{400, "invalid_installation_id", "Use a canonical UUIDv4 for the installation ID."}
	}
	return s.removeDevice(c, "installation_id = ?", installationID)
}

func (s server) deleteDevice(c fiber.Ctx) error {
	deviceID := c.Params("deviceID")
	if !isUUIDv4(deviceID) {
		return apiError{400, "invalid_device_id", "Use a canonical UUIDv4 for the device ID."}
	}
	return s.removeDevice(c, "id = ?", deviceID)
}

func (s server) removeDevice(c fiber.Ctx, condition, id string) error {
	if err := s.db.Where("account_id = ?", currentSession(c).AccountID).
		Where(condition, id).Delete(&device{}).Error; err != nil {
		return err
	}
	return c.Status(204).Send(nil)
}

func isUUIDv4(value string) bool {
	id, err := uuid.Parse(value)
	return err == nil && id.Version() == 4 && id.Variant() == uuid.RFC4122 && id.String() == value
}
