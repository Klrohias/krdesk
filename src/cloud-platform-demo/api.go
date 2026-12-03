package main

import (
	"encoding/json"
	"errors"
	"log"
	"mime"
	"time"
	"unicode/utf8"

	"github.com/gofiber/fiber/v3"
	"github.com/gofiber/fiber/v3/middleware/limiter"
	"github.com/gofiber/fiber/v3/middleware/recover"
	"gorm.io/gorm"
)

type server struct {
	db    *gorm.DB
	peers *rendezvous
}

type apiError struct {
	status  int
	code    string
	message string
}

func (err apiError) Error() string { return err.message }

func newApp(db *gorm.DB, stun ...string) *fiber.App {
	s := server{db: db}
	app := fiber.New(fiber.Config{
		AppName:      "krdesk cloud platform demo",
		BodyLimit:    8 * 1024,
		ReadTimeout:  10 * time.Second,
		WriteTimeout: 10 * time.Second,
		IdleTimeout:  30 * time.Second,
		ErrorHandler: respondError,
	})
	app.Use(func(c fiber.Ctx) error {
		c.Set("X-Content-Type-Options", "nosniff")
		c.Set("Cache-Control", "no-store")
		return c.Next()
	})
	app.Use(recover.New())
	mountWeb(app)

	api := app.Group("/api/v1")
	s.peers = mountP2P(api, s, append([]string{}, stun...))
	credentialsLimit := limiter.New(limiter.Config{
		Max:        12,
		Expiration: time.Minute,
		LimitReached: func(c fiber.Ctx) error {
			return apiError{429, "rate_limited", "Too many account requests. Try again shortly."}
		},
	})
	api.Post("/accounts", credentialsLimit, s.createAccount)
	api.Post("/sessions", credentialsLimit, s.login)
	api.Delete("/sessions/current", s.authenticate, s.logout)
	api.Get("/account", s.authenticate, s.currentAccount)
	api.Get("/devices", s.authenticate, s.listDevices)
	api.Put("/devices/installations/:installationID", s.authenticate, s.registerDevice)
	api.Delete("/devices/installations/:installationID", s.authenticate, s.unregisterDevice)
	api.Put("/devices/:deviceID/name", s.authenticate, s.renameDevice)
	api.Delete("/devices/:deviceID", s.authenticate, s.deleteDevice)
	return app
}

func respondError(c fiber.Ctx, err error) error {
	var response apiError
	var httpError *fiber.Error
	switch {
	case errors.As(err, &response):
	case errors.As(err, &httpError) && httpError.Code < 500:
		switch httpError.Code {
		case 404:
			response = apiError{404, "not_found", "The requested resource does not exist."}
		case 405:
			response = apiError{405, "method_not_allowed", "The request method is not supported."}
		case 413:
			response = apiError{413, "request_too_large", "The request exceeds 8 KiB."}
		default:
			response = apiError{httpError.Code, "invalid_request", "The request could not be processed."}
		}
	default:
		log.Printf("request failed: %v", err)
		response = apiError{500, "internal_error", "The server could not complete the request."}
	}
	return c.Status(response.status).JSON(fiber.Map{"error": fiber.Map{
		"code": response.code, "message": response.message,
	}})
}

func readJSON(c fiber.Ctx, destination any) error {
	contentType, _, err := mime.ParseMediaType(c.Get(fiber.HeaderContentType))
	if err != nil || contentType != fiber.MIMEApplicationJSON {
		return apiError{415, "unsupported_media_type", "Set Content-Type to application/json."}
	}
	body := c.Body()
	if !utf8.Valid(body) || json.Unmarshal(body, destination) != nil {
		return apiError{400, "invalid_json", "Supply a valid UTF-8 JSON body."}
	}
	return nil
}
