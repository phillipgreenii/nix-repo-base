package db

import (
	"context"
	"database/sql"
)

var Conn *sql.DB

func Count(ctx context.Context) int {
	var n int
	_ = Conn.QueryRowContext(ctx, "select count(*) from t").Scan(&n)
	return n
}
