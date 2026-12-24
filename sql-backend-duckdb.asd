(defsystem "sql-backend-duckdb"
  :version "0.1.0"
  :description "sql-protocol backend — DuckDB via cl-stack-duckdb (:driver :duckdb)"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ((:version "sql-protocol" "0.2.0") "cl-stack-duckdb" "bordeaux-threads" "trivial-garbage")
  :serial t
  :pathname "src"
  :components ((:file "package")
               (:file "backend"))
  :in-order-to ((test-op (test-op "sql-backend-duckdb/tests"))))

(defsystem "sql-backend-duckdb/tests"
  :depends-on ("sql-backend-duckdb" (:version "rove" "0.15.1")
               (:version "rove-fixtures" "0.1.2"))
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "backend-test"))
  :perform (test-op (o c)
             (unless (symbol-call :rove :run c)
               (error "tests failed for ~A" (component-name c)))))
