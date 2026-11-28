(in-package #:sql-backend-duckdb/tests)

(deftest crud-plist-rows
  (sql-protocol:with-connection (c :driver :duckdb)
    (ok (eq :duckdb (sql-protocol:connection-driver c)))
    (sql-protocol:execute c "CREATE TABLE users (id INTEGER PRIMARY KEY, name VARCHAR NOT NULL, note VARCHAR)")
    (let ((r (sql-protocol:execute c "INSERT INTO users VALUES (?, ?, ?), (?, ?, ?)"
                                   '(1 "ada" nil 2 "grace" "x"))))
      (ok (= 2 (sql-backend-duckdb::result-rows-changed r)))
      (ok (null (sql-protocol:fetch r)) "DML has no rows"))
    (let ((rows (sql-protocol:fetch-all (sql-protocol:execute c "SELECT id, name, note FROM users ORDER BY id"))))
      (ok (equal '((:id 1 :name "ada" :note nil) (:id 2 :name "grace" :note "x")) rows)
          "plist rows, NULL is NIL"))
    (ok (equal '((("id" . 1))) (sql-protocol:fetch-all (sql-protocol:execute c "SELECT 1 AS id")
                                                     :format :alist)))
    (ok (equal '((1 "ada")) (sql-protocol:fetch-all (sql-protocol:execute c "SELECT id, name FROM users WHERE id = ?" '(1))
                                                    :format :values)))))

(deftest fetch-across-chunks-and-close
  (sql-protocol:with-connection (c :driver :duckdb)
    (let ((r (sql-protocol:execute c "SELECT i FROM range(5000) t(i)")))
      (ok (equal '(:i 0) (sql-protocol:fetch r)))
      (ok (= 4999 (length (sql-protocol:fetch-all r))) "rest of the rows, across chunks")
      (ok (null (sql-protocol:raw-query r)) "exhausted result is closed")
      (ok (null (sql-protocol:fetch r))))
    (let ((r (sql-protocol:execute c "SELECT i FROM range(5000) t(i)")))
      (sql-protocol:fetch r)
      (sql-protocol:close-result r)
      (sql-protocol:close-result r)
      (ok (null (sql-protocol:fetch r)) "closed early"))))

(deftest transactions
  (sql-protocol:with-connection (c :driver :duckdb)
    (sql-protocol:execute c "CREATE TABLE items (label VARCHAR)")
    (ok (signals (sql-protocol:with-transaction (c)
                   (sql-protocol:execute c "INSERT INTO items VALUES ('gone')")
                   (error "boom"))
                 'simple-error))
    (ok (null (sql-protocol:fetch-all (sql-protocol:execute c "SELECT * FROM items"))) "rolled back")
    (sql-protocol:with-transaction (c)
      (sql-protocol:execute c "INSERT INTO items VALUES ('kept')"))
    (ok (equal '((:label "kept")) (sql-protocol:fetch-all (sql-protocol:execute c "SELECT * FROM items"))))))

(deftest error-mapping
  (sql-protocol:with-connection (c :driver :duckdb)
    (ok (signals (sql-protocol:execute c "SELECT * FROM missing") 'sql-protocol:sql-programming-error))
    (ok (signals (sql-protocol:execute c "SELEC 1") 'sql-protocol:sql-programming-error))
    (sql-protocol:execute c "CREATE TABLE u (id INTEGER PRIMARY KEY)")
    (sql-protocol:execute c "INSERT INTO u VALUES (1)")
    (ok (signals (sql-protocol:execute c "INSERT INTO u VALUES (?)" '(1)) 'sql-protocol:sql-integrity-error))
    (ok (signals (sql-protocol:execute c "SELECT 1/0::INTEGER + 'x'::INTEGER") 'sql-protocol:sql-error))
    (ok (sql-protocol:ping c) "still alive after errors")))

(deftest disconnect-and-ping
  (let ((c (sql-protocol:connect :driver :duckdb)))
    (ok (sql-protocol:ping c))
    (sql-protocol:disconnect c)
    (sql-protocol:disconnect c)
    (ok (null (sql-protocol:ping c)))
    (ok (signals (sql-protocol:execute c "SELECT 1") 'sql-protocol:sql-connection-error))))

(deftest memory-databases-are-private
  (sql-protocol:with-connection (a :driver :duckdb)
    (sql-protocol:with-connection (b :driver :duckdb :database-name ":memory:")
      (sql-protocol:execute a "CREATE TABLE only_a (x INTEGER)")
      (ok (signals (sql-protocol:execute b "SELECT * FROM only_a") 'sql-protocol:sql-programming-error)))))

(deftest file-database-shared-by-a-pool
  (let ((path (temp-db-path)))
    (unwind-protect
         (let ((pool (sql-protocol:make-pool (gethash :duckdb sql-protocol:*sql-driver-backends*)
                                             :database-name path :max 2 :timeout 1)))
           (unwind-protect
                (let ((c1 (sql-protocol:pool-connect pool))
                      (c2 (sql-protocol:pool-connect pool)))
                  (sql-protocol:execute c1 "CREATE TABLE shared (x INTEGER)")
                  (sql-protocol:execute c1 "INSERT INTO shared VALUES (42)")
                  (ok (equal '((:x 42)) (sql-protocol:fetch-all (sql-protocol:execute c2 "SELECT x FROM shared")))
                      "two connections, one database instance")
                  (sql-protocol:pool-release pool c1)
                  (sql-protocol:pool-release pool c2))
             (sql-protocol:shutdown-pool pool))
           (ok (zerop (hash-table-count sql-backend-duckdb::*databases*))
               "instance closed with its last connection")
           (sql-protocol:with-connection (c :driver :duckdb :database-name path
                                          :options '(:access_mode "READ_ONLY"))
             (ok (equal '((:x 42)) (sql-protocol:fetch-all (sql-protocol:execute c "SELECT x FROM shared")))
                 "persisted")))
      (delete-db path))))

(deftest analytics-over-parquet
  (let ((path (concatenate 'string (temp-db-path) ".parquet")))
    (unwind-protect
         (sql-protocol:with-connection (c :driver :duckdb)
           (sql-protocol:execute c (format nil "COPY (SELECT i, i % 3 AS g FROM range(100000) t(i)) TO '~a' (FORMAT parquet)" path))
           (ok (equal '((:g 0 :n 33334) (:g 1 :n 33333) (:g 2 :n 33333))
                      (sql-protocol:fetch-all
                       (sql-protocol:execute c (format nil "SELECT g, count(*) AS n FROM read_parquet('~a') GROUP BY g ORDER BY g" path))))))
      (uiop:delete-file-if-exists path))))
