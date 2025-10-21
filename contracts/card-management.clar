;; Bank Card Management Contract
;; Handles card application processing, production tracking, and activation workflows

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-not-authorized (err u100))
(define-constant err-not-found (err u101))
(define-constant err-invalid-status (err u102))
(define-constant err-card-exists (err u103))
(define-constant err-invalid-data (err u104))

;; Data Variables
(define-data-var next-card-id uint u1)
(define-data-var next-application-id uint u1)

;; Data Maps
(define-map authorized-issuers principal bool)
(define-map card-applications {app-id: uint} {
  applicant-name: (string-ascii 50),
  applicant-address: (string-ascii 100),
  card-type: (string-ascii 20),
  requested-limit: uint,
  status: (string-ascii 20),
  submitted-at: uint,
  processed-by: (optional principal)
})
(define-map issued-cards {card-id: uint} {
  application-id: uint,
  cardholder: (string-ascii 50),
  card-number-hash: (buff 32),
  card-type: (string-ascii 20),
  credit-limit: uint,
  issue-date: uint,
  expiry-date: uint,
  status: (string-ascii 20)
})
(define-map card-activations {card-id: uint} {
  activation-code: (string-ascii 10),
  activated: bool,
  activation-date: (optional uint),
  pin-set: bool
})
(define-map production-queue {card-id: uint} {
  production-status: (string-ascii 20),
  batch-number: uint,
  estimated-completion: uint,
  quality-checked: bool
})

;; Read-only functions
(define-read-only (get-card-application (app-id uint))
  (map-get? card-applications {app-id: app-id})
)

(define-read-only (get-issued-card (card-id uint))
  (map-get? issued-cards {card-id: card-id})
)

(define-read-only (get-card-activation-status (card-id uint))
  (map-get? card-activations {card-id: card-id})
)

(define-read-only (get-production-status (card-id uint))
  (map-get? production-queue {card-id: card-id})
)

(define-read-only (is-authorized-issuer (issuer principal))
  (default-to false (map-get? authorized-issuers issuer))
)

;; Private functions
(define-private (is-authorized)
  (or (is-eq tx-sender contract-owner)
      (is-authorized-issuer tx-sender))
)

(define-private (generate-card-hash (card-number (string-ascii 20)))
  (sha256 (unwrap! (to-consensus-buff? card-number) 0x0000000000000000000000000000000000000000000000000000000000000000))
)

;; Public functions
(define-public (add-authorized-issuer (issuer principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-not-authorized)
    (map-set authorized-issuers issuer true)
    (ok true)
  )
)

(define-public (submit-card-application (applicant-name (string-ascii 50)) (applicant-address (string-ascii 100)) 
                                      (card-type (string-ascii 20)) (requested-limit uint))
  (let ((app-id (var-get next-application-id)))
    (asserts! (> (len applicant-name) u0) err-invalid-data)
    (asserts! (> requested-limit u0) err-invalid-data)
    (map-set card-applications
             {app-id: app-id}
             {applicant-name: applicant-name, applicant-address: applicant-address, 
              card-type: card-type, requested-limit: requested-limit, 
              status: "pending", submitted-at: stacks-block-height, processed-by: none})
    (var-set next-application-id (+ app-id u1))
    (ok app-id)
  )
)

(define-public (process-application (app-id uint) (approved bool) (approved-limit uint))
  (let ((application (unwrap! (get-card-application app-id) err-not-found)))
    (asserts! (is-authorized) err-not-authorized)
    (asserts! (is-eq (get status application) "pending") err-invalid-status)
    (if approved
      (begin
        (map-set card-applications
                 {app-id: app-id}
                 (merge application {status: "approved", processed-by: (some tx-sender)}))
        (try! (issue-card app-id approved-limit))
        (ok true)
      )
      (begin
        (map-set card-applications
                 {app-id: app-id}
                 (merge application {status: "rejected", processed-by: (some tx-sender)}))
        (ok false)
      )
    )
  )
)

(define-public (issue-card (app-id uint) (credit-limit uint))
  (let ((card-id (var-get next-card-id))
        (application (unwrap! (get-card-application app-id) err-not-found))
        (expiry-date (+ stacks-block-height u52560))) ;; ~1 year in blocks
    (asserts! (is-authorized) err-not-authorized)
    (asserts! (is-eq (get status application) "approved") err-invalid-status)
    (map-set issued-cards
             {card-id: card-id}
             {application-id: app-id, cardholder: (get applicant-name application), 
              card-number-hash: (generate-card-hash "placeholder-number"), 
              card-type: (get card-type application), credit-limit: credit-limit,
              issue-date: stacks-block-height, expiry-date: expiry-date, status: "issued"})
    (map-set production-queue
             {card-id: card-id}
             {production-status: "queued", batch-number: u1, 
              estimated-completion: (+ stacks-block-height u144), quality-checked: false})
    (var-set next-card-id (+ card-id u1))
    (ok card-id)
  )
)

(define-public (update-production-status (card-id uint) (status (string-ascii 20)) (batch-number uint))
  (let ((production-info (unwrap! (get-production-status card-id) err-not-found)))
    (asserts! (is-authorized) err-not-authorized)
    (map-set production-queue
             {card-id: card-id}
             (merge production-info {production-status: status, batch-number: batch-number}))
    (ok true)
  )
)

(define-public (prepare-card-activation (card-id uint) (activation-code (string-ascii 10)))
  (let ((card-info (unwrap! (get-issued-card card-id) err-not-found)))
    (asserts! (is-authorized) err-not-authorized)
    (asserts! (is-eq (get status card-info) "issued") err-invalid-status)
    (map-set card-activations
             {card-id: card-id}
             {activation-code: activation-code, activated: false, activation-date: none, pin-set: false})
    (ok true)
  )
)

(define-public (activate-card (card-id uint) (provided-code (string-ascii 10)))
  (let ((activation-info (unwrap! (get-card-activation-status card-id) err-not-found))
        (card-info (unwrap! (get-issued-card card-id) err-not-found)))
    (asserts! (is-eq provided-code (get activation-code activation-info)) err-invalid-data)
    (asserts! (is-eq (get activated activation-info) false) err-invalid-status)
    (map-set card-activations
             {card-id: card-id}
             (merge activation-info {activated: true, activation-date: (some stacks-block-height)}))
    (map-set issued-cards
             {card-id: card-id}
             (merge card-info {status: "active"}))
    (ok true)
  )
)

