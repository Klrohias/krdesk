package main

import (
	"flag"
	"fmt"
	"log"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	"gorm.io/driver/sqlite"
	"gorm.io/gorm"
	"gorm.io/gorm/logger"
)

func main() {
	addr := flag.String("addr", "127.0.0.1:8080", "HTTP listen address")
	path := flag.String("db", "data/krdesk.sqlite", "SQLite database path")
	stun := flag.String("stun", "", "UDP address for the built-in STUN service")
	stunURL := flag.String("stun-url", "", "Public STUN URL advertised to clients")
	flag.Parse()

	if err := run(*addr, *path, *stun, *stunURL); err != nil {
		log.Fatal(err)
	}
}

func run(addr, path, stunAddr, stunURL string) error {
	db, err := openDatabase(path)
	if err != nil {
		return err
	}
	pool, err := db.DB()
	if err != nil {
		return err
	}
	defer pool.Close()
	var urls []string
	if stunURL != "" {
		urls = append(urls, stunURL)
	}
	if stunAddr != "" {
		listener, err := startSTUN(stunAddr)
		if err != nil {
			return err
		}
		defer listener.Close()
	}
	return newApp(db, urls...).Listen(addr)
}

func openDatabase(path string) (*gorm.DB, error) {
	absPath, err := filepath.Abs(path)
	if err != nil {
		return nil, err
	}
	if err := os.MkdirAll(filepath.Dir(absPath), 0700); err != nil {
		return nil, err
	}
	file, err := os.OpenFile(absPath, os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return nil, err
	}
	if err := file.Close(); err != nil {
		return nil, err
	}
	uriPath := filepath.ToSlash(absPath)
	if !strings.HasPrefix(uriPath, "/") {
		uriPath = "/" + uriPath
	}
	dsn := url.URL{Scheme: "file", Path: uriPath, RawQuery: "_foreign_keys=on&_busy_timeout=5000"}
	db, err := gorm.Open(sqlite.Open(dsn.String()), &gorm.Config{
		TranslateError: true,
		Logger:         logger.Default.LogMode(logger.Silent),
		NowFunc:        func() time.Time { return time.Now().UTC() },
	})
	if err != nil {
		return nil, fmt.Errorf("open SQLite: %w", err)
	}
	pool, err := db.DB()
	if err != nil {
		return nil, err
	}
	pool.SetMaxOpenConns(1)
	if err := db.Transaction(func(tx *gorm.DB) error {
		if err := tx.AutoMigrate(&account{}, &session{}, &device{}, &deviceNumber{}); err != nil {
			return err
		}
		return backfillDeviceNumbers(tx)
	}); err != nil {
		pool.Close()
		return nil, fmt.Errorf("migrate SQLite: %w", err)
	}
	return db, nil
}
