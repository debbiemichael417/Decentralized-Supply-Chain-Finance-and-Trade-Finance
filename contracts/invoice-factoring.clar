;; Invoice Factoring Contract
;; Provides working capital to businesses by purchasing accounts receivable

;; Constants
(define-constant CONTRACT-OWNER tx-sender)
(define-constant ERR-NOT-AUTHORIZED (err u100))
(define-constant ERR-INVALID-AMOUNT (err u101))
(define-constant ERR-INVALID-TERMS (err u102))
(define-constant ERR-INVOICE-NOT-FOUND (err u103))
(define-constant ERR-INVOICE-ALREADY-FACTORED (err u104))
(define-constant ERR-INSUFFICIENT-FUNDS (err u105))
(define-constant ERR-PAYMENT-OVERDUE (err u106))
(define-constant ERR-INVALID-STATUS (err u107))

;; Data Variables
(define-data-var next-invoice-id uint u1)
(define-data-var contract-balance uint u0)
(define-data-var factoring-fee-rate uint u300) ;; 3% in basis points
(define-data-var max-advance-rate uint u8000) ;; 80% in basis points

;; Data Maps
(define-map invoices uint {
  seller: principal,
  buyer: principal,
  amount: uint,
  advance-amount: uint,
  fee-amount: uint,
  payment-terms: uint,
  due-date: uint,
  status: (string-ascii 20),
  document-hash: (string-ascii 64),
  created-at: uint,
  factored-at: (optional uint),
  paid-at: (optional uint)
})

(define-map seller-stats principal {
  total-factored: uint,
  total-repaid: uint,
  default-count: uint,
  credit-score: uint
})

(define-map authorized-buyers principal bool)

;; Private Functions
(define-private (calculate-advance-amount (invoice-amount uint))
  (/ (* invoice-amount (var-get max-advance-rate)) u10000)
)

(define-private (calculate-fee-amount (invoice-amount uint))
  (/ (* invoice-amount (var-get factoring-fee-rate)) u10000)
)

(define-private (update-seller-stats (seller principal) (amount uint) (is-repaid bool))
  (let ((current-stats (default-to {total-factored: u0, total-repaid: u0, default-count: u0, credit-score: u750}
                                  (map-get? seller-stats seller))))
    (if is-repaid
      (map-set seller-stats seller
        (merge current-stats {
          total-repaid: (+ (get total-repaid current-stats) amount),
          credit-score: (if (> (+ (get credit-score current-stats) u10) u850)
                           u850
                           (+ (get credit-score current-stats) u10))
        }))
      (map-set seller-stats seller
        (merge current-stats {
          total-factored: (+ (get total-factored current-stats) amount)
        }))
    )
  )
)

;; Public Functions

;; Submit invoice for factoring
(define-public (submit-invoice (amount uint) (payment-terms uint) (buyer principal) (document-hash (string-ascii 64)))
  (let ((invoice-id (var-get next-invoice-id))
        (advance-amount (calculate-advance-amount amount))
        (fee-amount (calculate-fee-amount amount))
        (due-date (+ block-height payment-terms)))

    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    (asserts! (and (>= payment-terms u1) (<= payment-terms u365)) ERR-INVALID-TERMS)
    (asserts! (default-to false (map-get? authorized-buyers buyer)) ERR-NOT-AUTHORIZED)

    (map-set invoices invoice-id {
      seller: tx-sender,
      buyer: buyer,
      amount: amount,
      advance-amount: advance-amount,
      fee-amount: fee-amount,
      payment-terms: payment-terms,
      due-date: due-date,
      status: "submitted",
      document-hash: document-hash,
      created-at: block-height,
      factored-at: none,
      paid-at: none
    })

    (var-set next-invoice-id (+ invoice-id u1))
    (print {event: "invoice-submitted", invoice-id: invoice-id, seller: tx-sender, amount: amount})
    (ok invoice-id)
  )
)

;; Factor an invoice (advance funds to seller)
(define-public (factor-invoice (invoice-id uint))
  (let ((invoice (unwrap! (map-get? invoices invoice-id) ERR-INVOICE-NOT-FOUND)))

    (asserts! (is-eq (get status invoice) "submitted") ERR-INVALID-STATUS)
    (asserts! (>= (var-get contract-balance) (get advance-amount invoice)) ERR-INSUFFICIENT-FUNDS)

    ;; Transfer advance amount to seller
    (try! (stx-transfer? (get advance-amount invoice) (as-contract tx-sender) (get seller invoice)))

    ;; Update invoice status
    (map-set invoices invoice-id
      (merge invoice {
        status: "factored",
        factored-at: (some block-height)
      }))

    ;; Update contract balance
    (var-set contract-balance (- (var-get contract-balance) (get advance-amount invoice)))

    ;; Update seller stats
    (update-seller-stats (get seller invoice) (get amount invoice) false)

    (print {event: "invoice-factored", invoice-id: invoice-id, advance-amount: (get advance-amount invoice)})
    (ok true)
  )
)

;; Buyer pays the invoice
(define-public (pay-invoice (invoice-id uint))
  (let ((invoice (unwrap! (map-get? invoices invoice-id) ERR-INVOICE-NOT-FOUND)))

    (asserts! (is-eq tx-sender (get buyer invoice)) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get status invoice) "factored") ERR-INVALID-STATUS)

    ;; Transfer full invoice amount from buyer to contract
    (try! (stx-transfer? (get amount invoice) tx-sender (as-contract tx-sender)))

    ;; Update invoice status
    (map-set invoices invoice-id
      (merge invoice {
        status: "paid",
        paid-at: (some block-height)
      }))

    ;; Update contract balance
    (var-set contract-balance (+ (var-get contract-balance) (get amount invoice)))

    ;; Update seller stats
    (update-seller-stats (get seller invoice) (get amount invoice) true)

    (print {event: "invoice-paid", invoice-id: invoice-id, amount: (get amount invoice)})
    (ok true)
  )
)

;; Admin function to add authorized buyer
(define-public (add-authorized-buyer (buyer principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (map-set authorized-buyers buyer true)
    (print {event: "buyer-authorized", buyer: buyer})
    (ok true)
  )
)

;; Admin function to deposit funds
(define-public (deposit-funds (amount uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    (var-set contract-balance (+ (var-get contract-balance) amount))
    (print {event: "funds-deposited", amount: amount})
    (ok true)
  )
)

;; Read-only functions
(define-read-only (get-invoice (invoice-id uint))
  (map-get? invoices invoice-id)
)

(define-read-only (get-seller-stats (seller principal))
  (map-get? seller-stats seller)
)

(define-read-only (get-contract-balance)
  (var-get contract-balance)
)

(define-read-only (is-authorized-buyer (buyer principal))
  (default-to false (map-get? authorized-buyers buyer))
)
