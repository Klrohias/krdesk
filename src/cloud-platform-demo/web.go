package main

import (
	_ "embed"

	"github.com/gofiber/fiber/v3"
)

//go:embed web/index.html
var indexHTML []byte

//go:embed web/app.js
var appJS []byte

//go:embed web/app.css
var appCSS []byte

func mountWeb(app *fiber.App) {
	app.Get("/", func(c fiber.Ctx) error {
		c.Set("Content-Security-Policy", "default-src 'self'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'")
		return c.Type("html", "utf-8").Send(indexHTML)
	})
	app.Get("/app.js", func(c fiber.Ctx) error {
		return c.Type("js", "utf-8").Send(appJS)
	})
	app.Get("/app.css", func(c fiber.Ctx) error {
		return c.Type("css", "utf-8").Send(appCSS)
	})
}
