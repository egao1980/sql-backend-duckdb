# sql-backend-duckdb

[sql-protocol](https://github.com/egao1980/sql-protocol) driver `:duckdb` over
[cl-stack-duckdb](https://github.com/egao1980/cl-stack-duckdb) (DuckDB v2.0.1,
natives from the cl-repository overlay). Tracks
[egao1980/cl-stack#477](https://github.com/egao1980/cl-stack/issues/477).

```lisp
(asdf:load-system "sql-backend-duckdb")

(stack-sql:with-connection (c :driver :duckdb)            ; private in-memory DB
  (stack-sql:execute c "CREATE TABLE t AS SELECT * FROM read_parquet('events.parquet')")
  (stack-sql:fetch-all (stack-sql:execute c "SELECT kind, count(*) AS n FROM t GROUP BY kind")))
;; → ((:kind "click" :n 120) …)

(stack-sql:with-connection (c :driver :duckdb :database-name "analytics.duckdb"
                              :options '(:threads 4))
  (stack-sql:with-transaction (c)
    (stack-sql:execute c "INSERT INTO t VALUES (?, ?)" '("view" 1))))
```

| | |
|--|--|
| `:database-name` | file path; NIL / `":memory:"` = private in-memory DB per connection |
| `:options` | DuckDB config plist (`:threads`, `:memory_limit`, `:access_mode`, …) |
| rows | plists with upcased keyword keys (`:format :alist` / `:values` too); top-level NULL is NIL |
| params | NIL / `:null` → NULL, `T` / `:false` → booleans; integers, reals, strings, octets |
| errors | constraint → `sql-integrity-error`; parser/binder/catalog → `sql-programming-error`; else `sql-operational-error` |

Connections to one file share a DuckDB instance (DuckDB locks the file per
instance), so pools work; it closes with the last connection. Row results
free their native memory on exhaustion, `close-result`, or GC; DDL/DML results
at once. Bulk load and columnar reads: use `raw-connection` with the
`cl-stack-duckdb` appender / `do-chunks`.

## License

MIT
