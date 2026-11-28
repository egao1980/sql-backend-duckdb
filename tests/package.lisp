(defpackage #:sql-backend-duckdb/tests
  (:use #:cl #:rove))
(in-package #:sql-backend-duckdb/tests)

(defun temp-db-path ()
  (uiop:native-namestring
   (merge-pathnames (format nil "sql-backend-duckdb-~36r.duckdb"
                            (random (expt 36 6) (make-random-state t)))
                    (uiop:temporary-directory))))

(defun delete-db (path)
  (uiop:delete-file-if-exists path)
  (uiop:delete-file-if-exists (concatenate 'string path ".wal")))
