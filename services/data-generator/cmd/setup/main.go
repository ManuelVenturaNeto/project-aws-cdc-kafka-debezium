// Command setup creates the database schema and prepares the database for CDC
// (module 1). Idempotent: safe to run more than once.
package main

import (
	"context"
	"log"
	"os"
	"strings"

	"github.com/jackc/pgx/v5"

	"data-generator/internal/db"
)

var tables = []struct {
	name string
	ddl  string
}{
	{"movies", `
		CREATE TABLE IF NOT EXISTS movies (
			id SERIAL PRIMARY KEY,
			title TEXT NOT NULL,
			genre TEXT,
			release_year INT,
			duration_minutes INT,
			synopsis TEXT
		)`},
	{"users", `
		CREATE TABLE IF NOT EXISTS users (
			id SERIAL PRIMARY KEY,
			name TEXT NOT NULL,
			email TEXT NOT NULL UNIQUE
		)`},
	{"rentals", `
		CREATE TABLE IF NOT EXISTS rentals (
			id SERIAL PRIMARY KEY,
			user_id INT NOT NULL REFERENCES users(id),
			movie_id INT NOT NULL REFERENCES movies(id),
			start_date DATE NOT NULL,
			end_date DATE NOT NULL
		)`},
}

func getenv(key, fallback string) string {
	if value := os.Getenv(key); value != "" {
		return value
	}
	return fallback
}

func main() {
	ctx := context.Background()
	pool, err := db.Connect(ctx)
	if err != nil {
		log.Fatalf("connect: %v", err)
	}
	defer pool.Close()

	for _, t := range tables {
		if _, err := pool.Exec(ctx, t.ddl); err != nil {
			log.Fatalf("create table %s: %v", t.name, err)
		}
		log.Printf("table %s ready", t.name)
	}

	names := make([]string, 0, len(tables))
	for _, t := range tables {
		names = append(names, t.name)
	}

	for _, name := range names {
		stmt := "ALTER TABLE " + pgx.Identifier{name}.Sanitize() + " REPLICA IDENTITY FULL"
		if _, err := pool.Exec(ctx, stmt); err != nil {
			log.Fatalf("replica identity %s: %v", name, err)
		}
		log.Printf("table %s set to REPLICA IDENTITY FULL", name)
	}

	user := getenv("DB_USER", "postgres")
	grant := "GRANT rds_replication TO " + pgx.Identifier{user}.Sanitize()
	if _, err := pool.Exec(ctx, grant); err != nil {
		log.Printf("warning: %s failed (%v); expected outside RDS", grant, err)
	} else {
		log.Printf("granted rds_replication to %s", user)
	}

	publication := getenv("DEBEZIUM_PUBLICATION", "dbz_publication")

	var exists bool
	err = pool.QueryRow(ctx,
		"SELECT EXISTS (SELECT 1 FROM pg_publication WHERE pubname = $1)",
		publication,
	).Scan(&exists)
	if err != nil {
		log.Fatalf("check publication: %v", err)
	}

	if exists {
		log.Printf("publication %s already exists", publication)
	} else {
		quoted := make([]string, 0, len(names))
		for _, name := range names {
			quoted = append(quoted, pgx.Identifier{name}.Sanitize())
		}

		stmt := "CREATE PUBLICATION " + pgx.Identifier{publication}.Sanitize() +
			" FOR TABLE " + strings.Join(quoted, ", ")

		if _, err := pool.Exec(ctx, stmt); err != nil {
			log.Fatalf("create publication: %v", err)
		}
		log.Printf("publication %s created for %s", publication, strings.Join(names, ", "))
	}

	log.Println("schema setup complete")
}
