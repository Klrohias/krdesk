package main

import (
	"crypto/rand"
	"errors"
	"fmt"
	"math/big"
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
	PublicID       string    `gorm:"->;-:migration" json:"public_id"`
	Name           string    `gorm:"not null" json:"name"`
	Platform       string    `gorm:"not null" json:"platform"`
	CreatedAt      time.Time `json:"created_at"`
	UpdatedAt      time.Time `json:"updated_at"`
	P2PAvailable   bool      `gorm:"-" json:"p2p_available"`
	P2POnline      bool      `gorm:"-" json:"p2p_online"`
}

// A public ID belongs to an account and installation, even between registrations.
type deviceNumber struct {
	PublicID       string   `gorm:"primaryKey"`
	AccountID      uint     `gorm:"uniqueIndex:device_number_installation;not null"`
	Account        *account `gorm:"constraint:OnDelete:CASCADE"`
	InstallationID string   `gorm:"uniqueIndex:device_number_installation;not null"`
}

func validDeviceNumber(value string) bool {
	if len(value) != 9 || value[0] == '0' {
		return false
	}
	for _, digit := range value {
		if digit < '0' || digit > '9' {
			return false
		}
	}
	return true
}

func assignDeviceNumber(tx *gorm.DB, d device) (string, error) {
	var existing deviceNumber
	err := tx.First(&existing, "account_id = ? AND installation_id = ?", d.AccountID, d.InstallationID).Error
	if !errors.Is(err, gorm.ErrRecordNotFound) {
		return existing.PublicID, err
	}
	for range 32 {
		number, err := rand.Int(rand.Reader, big.NewInt(900_000_000))
		if err != nil {
			return "", err
		}
		mapping := deviceNumber{PublicID: fmt.Sprint(100_000_000 + number.Int64()), AccountID: d.AccountID, InstallationID: d.InstallationID}
		result := tx.Clauses(clause.OnConflict{Columns: []clause.Column{{Name: "public_id"}}, DoNothing: true}).Create(&mapping)
		if result.Error != nil || result.RowsAffected == 1 {
			return mapping.PublicID, result.Error
		}
	}
	return "", errors.New("unable to allocate public device ID")
}

const matchDeviceNumber = "device_numbers.account_id = devices.account_id AND device_numbers.installation_id = devices.installation_id"

func devicesWithNumber(db *gorm.DB) *gorm.DB {
	return db.Model(&device{}).Select("devices.*, device_numbers.public_id").Joins("JOIN device_numbers ON " + matchDeviceNumber)
}

func backfillDeviceNumbers(tx *gorm.DB) error {
	var devices []device
	if err := tx.Select("devices.*").Joins("LEFT JOIN device_numbers ON " + matchDeviceNumber).
		Where("device_numbers.public_id IS NULL").Find(&devices).Error; err != nil {
		return err
	}
	for _, d := range devices {
		if _, err := assignDeviceNumber(tx, d); err != nil {
			return err
		}
	}
	return nil
}

func (s server) listDevices(c fiber.Ctx) error {
	devices := make([]device, 0)
	if err := devicesWithNumber(s.db).Where("devices.account_id = ?", currentSession(c).AccountID).
		Order("devices.created_at DESC, devices.id ASC").Find(&devices).Error; err != nil {
		return err
	}
	for index := range devices {
		devices[index].P2POnline, devices[index].P2PAvailable = s.peers.status(devices[index])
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
		if _, err := assignDeviceNumber(tx, registration); err != nil {
			return err
		}
		if err := tx.Clauses(clause.OnConflict{
			Columns:   []clause.Column{{Name: "account_id"}, {Name: "installation_id"}},
			DoUpdates: clause.AssignmentColumns(updates),
		}).Create(&registration).Error; err != nil {
			return err
		}
		return devicesWithNumber(tx).First(&stored, "devices.account_id = ? AND devices.installation_id = ?", registration.AccountID, installationID).Error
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
	var number deviceNumber
	if err := s.db.First(&number, "account_id = ? AND installation_id = ?", updated.AccountID, updated.InstallationID).Error; err != nil {
		return err
	}
	updated.PublicID = number.PublicID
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
