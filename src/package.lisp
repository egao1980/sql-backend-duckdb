(defpackage #:sql-backend-duckdb
  (:use #:cl #:sql-protocol)
  (:local-nicknames (#:ddb #:cl-stack-duckdb))
  (:export #:duckdb-backend
           #:make-duckdb-backend
           #:use-duckdb-backend
           #:duckdb-sql-connection
           #:duckdb-sql-result))
