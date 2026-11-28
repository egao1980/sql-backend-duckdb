(in-package #:sql-backend-duckdb)

;;; sql-protocol driver :duckdb over cl-stack-duckdb.
;;;
;;; - :database-name is a file path, or NIL / ":memory:" for a private
;;;   in-memory database per connection (as sqlite3). Connections to the same
;;;   file share one DuckDB database instance (a second instance on the same
;;;   file would fight over its lock), closed with the last connection.
;;; - Rows are plists with upcased keyword keys; NULL is NIL at the top level
;;;   (cl-dbi shape). Nested values keep cl-stack-duckdb's shapes.
;;; - Statements that return no rows free their native result at once; row
;;;   results free it on exhaustion, CLOSE-RESULT, or GC.

(defclass duckdb-backend (sql-backend) ()
  (:documentation "sql-protocol backend for DuckDB."))

(defun make-duckdb-backend ()
  (make-instance 'duckdb-backend))

;;; Shared database instances (file paths only)

(defvar *databases* (make-hash-table :test #'equal)
  "Canonical path → (database . open-connection-count).")

(defvar *databases-lock* (bt2:make-lock :name "sql-backend-duckdb databases"))

(defun %memory-p (name)
  (or (null name) (equal name ":memory:") (equal name "")))

(defun %canonical-path (name)
  (let ((path (uiop:ensure-absolute-pathname (uiop:parse-native-namestring name)
                                             (uiop:getcwd))))
    (uiop:native-namestring path)))

(defun %acquire-database (name config)
  (if (%memory-p name)
      (values (ddb:open-database :config config) nil)
      (let ((key (%canonical-path name)))
        (bt2:with-lock-held (*databases-lock*)
          (let ((entry (gethash key *databases*)))
            (unless entry
              (setf entry (cons (ddb:open-database :path key :config config) 0)
                    (gethash key *databases*) entry))
            (incf (cdr entry))
            (values (car entry) key))))))

(defun %release-database (db key)
  (if (null key)
      (ddb:close-database db)
      (bt2:with-lock-held (*databases-lock*)
        (let ((entry (gethash key *databases*)))
          (when (and entry (zerop (decf (cdr entry))))
            (remhash key *databases*)
            (ddb:close-database (car entry)))))))

;;; Errors

(defun %sql-condition-type (e)
  (typecase e
    (ddb:duckdb-open-error 'sql-connection-error)
    (t (case (ddb:duckdb-error-type e)
         (:constraint 'sql-integrity-error)
         ((:parser :syntax :binder :catalog :invalid-input :mismatch-type
           :parameter-not-resolved :parameter-not-allowed :not-implemented)
          'sql-programming-error)
         (:connection 'sql-connection-error)
         (t 'sql-operational-error)))))

(defmacro with-duckdb-errors (&body body)
  "Resignal cl-stack-duckdb errors as sql-protocol conditions."
  `(handler-bind ((ddb:duckdb-error
                    (lambda (e)
                      (unless (typep e 'ddb:duckdb-unsupported-type) ; keeps its USE-VALUE restart
                        (error (%sql-condition-type e) :message (princ-to-string e))))))
     ,@body))

;;; Connection

(defclass duckdb-sql-connection (sql-connection)
  ((native :initarg :native :accessor %native)
   (database :initarg :database :reader %database)
   (database-key :initarg :database-key :reader %database-key))
  (:documentation "sql-connection whose RAW-CONNECTION is a cl-stack-duckdb connection."))

(defmethod backend-connect ((backend duckdb-backend)
                            &key database-name host port username password options
                            &allow-other-keys)
  "OPTIONS is a DuckDB config plist, e.g. (:threads 4 :access_mode \"READ_ONLY\")."
  (declare (ignore host port username password))
  (with-duckdb-errors
    (multiple-value-bind (db key)
        (%acquire-database (if (pathnamep database-name)
                               (uiop:native-namestring database-name)
                               database-name)
                           options)
      (let ((ok nil))
        (unwind-protect
             (prog1 (make-instance 'duckdb-sql-connection
                                   :native (ddb:open-connection db)
                                   :driver :duckdb
                                   :database db
                                   :database-key key)
               (setf ok t))
          (unless ok (%release-database db key)))))))

(defmethod raw-connection ((connection duckdb-sql-connection))
  "The cl-stack-duckdb connection, or NIL once disconnected."
  (%native connection))

(defmethod disconnect ((connection duckdb-sql-connection))
  (let ((raw (raw-connection connection)))
    (when raw
      (setf (%native connection) nil)
      (ddb:close-connection raw)
      (%release-database (%database connection) (%database-key connection))))
  (values))

(defun %raw (connection)
  (or (raw-connection connection)
      (error 'sql-connection-error :message "duckdb connection is closed")))

;;; Result

(defclass duckdb-sql-result (sql-result)
  ((keys :initarg :keys :reader %keys :documentation "Column keywords.")
   (names :initarg :names :reader %names :documentation "Column name strings.")
   (inner :initarg :inner :accessor %inner :documentation "cl-stack-duckdb result, NIL once closed.")
   (columns :initform nil :accessor %columns :documentation "Current chunk, a list of column vectors.")
   (row :initform 0 :accessor %row)
   (rows :initform 0 :accessor %rows)
   (rows-changed :initarg :rows-changed :initform nil :reader result-rows-changed))
  (:documentation "sql-result over a cl-stack-duckdb result (RAW-QUERY), read chunk by chunk."))

(defun %wrap-result (inner)
  (if (eq (ddb:result-return-type inner) :query-result)
      (let* ((names (ddb:result-column-names inner))
             (result (make-instance 'duckdb-sql-result
                                    :inner inner
                                    :names names
                                    :keys (mapcar (lambda (n) (intern (string-upcase n) :keyword))
                                                  names))))
        (tg:finalize result (lambda () (ddb:destroy-result inner)))
        result)
      (let ((changed (ddb:result-rows-changed inner)))
        (ddb:destroy-result inner)
        (make-instance 'duckdb-sql-result :inner nil :names '() :keys '()
                                          :rows-changed changed))))

(defmethod execute ((connection duckdb-sql-connection) sql &optional params)
  (check-type sql string)
  (with-duckdb-errors
    (%wrap-result (ddb:execute (%raw connection) sql params))))

(defmethod close-result ((result duckdb-sql-result))
  (let ((inner (%inner result)))
    (when inner
      (setf (%inner result) nil
            (%columns result) nil)
      (ddb:destroy-result inner)))
  (values))

(defun %next-row (result)
  "Next row as a simple-vector, or NIL (closing RESULT) when exhausted."
  (loop
    (when (< (%row result) (%rows result))
      (let ((i (%row result)))
        (incf (%row result))
        (return (map 'simple-vector (lambda (column) (svref column i)) (%columns result)))))
    (let ((inner (%inner result)))
      (unless inner (return nil))
      (let ((chunk (with-duckdb-errors (ddb:fetch-chunk inner))))
        (unless chunk
          (close-result result)
          (return nil))
        (unwind-protect
             (with-duckdb-errors
               (setf (%columns result)
                     (loop for c below (ddb:chunk-column-count chunk)
                           collect (ddb:chunk-column-values chunk c))
                     (%rows result) (ddb:chunk-row-count chunk)
                     (%row result) 0))
          (ddb:destroy-chunk chunk))))))

(defmethod raw-query ((result duckdb-sql-result))
  "The cl-stack-duckdb result, or NIL once closed or exhausted."
  (%inner result))

(defun %null->nil (v) (if (eq v :null) nil v))

(defun %format-row (result values format)
  (ecase format
    (:plist (loop for k in (%keys result) for v across values
                  collect k collect (%null->nil v)))
    (:alist (loop for n in (%names result) for v across values
                  collect (cons n (%null->nil v))))
    (:values (map 'list #'%null->nil values))))

(defmethod fetch ((result duckdb-sql-result) &key (format :plist))
  (let ((values (%next-row result)))
    (and values (%format-row result values format))))

(defmethod fetch-all ((result duckdb-sql-result) &key (format :plist))
  (loop for values = (%next-row result)
        while values
        collect (%format-row result values format)))

;;; Ping / transactions: run and free the result, nothing left for GC.

(defun %run (connection sql)
  (with-duckdb-errors
    (ddb:destroy-result (ddb:query (%raw connection) sql)))
  (values))

(defmethod ping ((connection duckdb-sql-connection))
  (and (raw-connection connection)
       (handler-case (progn (%run connection "SELECT 1") t)
         (sql-error () nil))))

(defmethod begin-transaction ((connection duckdb-sql-connection))
  (%run connection "BEGIN TRANSACTION"))

(defmethod commit-transaction ((connection duckdb-sql-connection))
  (%run connection "COMMIT"))

(defmethod rollback-transaction ((connection duckdb-sql-connection))
  (%run connection "ROLLBACK"))

(defun use-duckdb-backend ()
  "Register :duckdb. Does NOT replace *SQL-BACKEND*."
  (let ((backend (make-duckdb-backend)))
    (register-sql-backend :duckdb backend)
    backend))

(use-duckdb-backend)
