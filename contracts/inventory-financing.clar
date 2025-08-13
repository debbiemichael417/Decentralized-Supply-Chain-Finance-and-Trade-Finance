;; Inventory Financing Contract
;; Provides loans secured by business inventory and raw materials

;; Constants
(define-constant CONTRACT-OWNER tx-sender)
(define-constant ERR-NOT-AUTHORIZED (err u300))
(define-constant ERR-INVALID-AMOUNT (err u301))
(define-constant ERR-INSUFFICIENT-COLLATERAL (err u302))
(define-constant ERR-LOAN-NOT-FOUND (err u303))
(define-constant ERR-LOAN-ALREADY-REPAID (err u304))
(define-constant ERR-INSUFFICIENT-FUNDS (err u305))
(define-constant ERR-LIQUIDATION-THRESHOLD (err u306))
(define-constant ERR-INVALID-STATUS (err u307))

;; Data Variables
(define-data-var next-loan-id uint u1)
(define-data-var contract-balance uint u0)
(define-data-var min-collateral-ratio uint u15000) ;; 150% in basis points
(define-data-var liquidation-threshold uint u12000) ;; 120% in basis points
(define-data-var interest-rate uint u1200) ;; 12% annual in basis points

;; Data Maps
(define-map inventory-loans uint {
  borrower: principal,
  loan-amount: uint,
  collateral-value: uint,
  interest-rate: uint,
  loan-term: uint,
  due-date: uint,
  status: (string-ascii 20),
  inventory-hash: (string-ascii 64),
  created-at: uint,
  repaid-at: (optional uint),
  liquidated-at: (optional uint)
})

(define-map inventory-items uint {
  item-type: (string-ascii 50),
  quantity: uint,
  unit-value: uint,
  total-value: uint,
  location: (string-ascii 100),
  condition: (string-ascii 20),
  last-updated: uint
})

(define-map borrower-profiles principal {
  total-borrowed: uint,
  total-repaid: uint,
  active-loans: uint,
  credit-score: uint,
  default-count: uint
})

(define-map authorized-appraisers principal bool)

;; Private Functions
(define-private (calculate-interest (principal-amount uint) (days uint))
  (/ (* (* principal-amount (var-get interest-rate)) days) (* u10000 u365))
)

(define-private (calculate-collateral-ratio (loan-amount uint) (collateral-value uint))
  (if (> collateral-value u0)
    (/ (* collateral-value u10000) loan-amount)
    u0)
)

(define-private (is-undercollateralized (loan-id uint))
  (match (map-get? inventory-loans loan-id)
    loan (let ((current-ratio (calculate-collateral-ratio (get loan-amount loan) (get collateral-value loan))))
           (< current-ratio (var-get liquidation-threshold)))
    false
  )
)

;; Public Functions

;; Apply for inventory financing
(define-public (apply-for-loan
  (loan-amount uint)
  (collateral-value uint)
  (loan-term uint)
  (inventory-hash (string-ascii 64)))

  (let ((loan-id (var-get next-loan-id))
        (collateral-ratio (calculate-collateral-ratio loan-amount collateral-value))
        (due-date (+ block-height loan-term)))

    (asserts! (> loan-amount u0) ERR-INVALID-AMOUNT)
    (asserts! (>= collateral-ratio (var-get min-collateral-ratio)) ERR-INSUFFICIENT-COLLATERAL)
    (asserts! (and (>= loan-term u30) (<= loan-term u365)) ERR-INVALID-AMOUNT)
    (asserts! (>= (var-get contract-balance) loan-amount) ERR-INSUFFICIENT-FUNDS)

    ;; Transfer loan amount to borrower
    (try! (as-contract (stx-transfer? loan-amount tx-sender tx-sender)))

    ;; Create loan record
    (map-set inventory-loans loan-id {
      borrower: tx-sender,
      loan-amount: loan-amount,
      collateral-value: collateral-value,
      interest-rate: (var-get interest-rate),
      loan-term: loan-term,
      due-date: due-date,
      status: "active",
      inventory-hash: inventory-hash,
      created-at: block-height,
      repaid-at: none,
      liquidated-at: none
    })

    ;; Update contract balance
    (var-set contract-balance (- (var-get contract-balance) loan-amount))
    (var-set next-loan-id (+ loan-id u1))

    ;; Update borrower profile
    (let ((profile (default-to {total-borrowed: u0, total-repaid: u0, active-loans: u0, credit-score: u750, default-count: u0}
                               (map-get? borrower-profiles tx-sender))))
      (map-set borrower-profiles tx-sender
        (merge profile {
          total-borrowed: (+ (get total-borrowed profile) loan-amount),
          active-loans: (+ (get active-loans profile) u1)
        })))

    (print {event: "loan-approved", loan-id: loan-id, borrower: tx-sender, amount: loan-amount})
    (ok loan-id)
  )
)

;; Repay loan
(define-public (repay-loan (loan-id uint))
  (let ((loan (unwrap! (map-get? inventory-loans loan-id) ERR-LOAN-NOT-FOUND))
        (days-elapsed (- block-height (get created-at loan)))
        (interest-amount (calculate-interest (get loan-amount loan) days-elapsed))
        (total-repayment (+ (get loan-amount loan) interest-amount)))

    (asserts! (is-eq tx-sender (get borrower loan)) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get status loan) "active") ERR-LOAN-ALREADY-REPAID)

    ;; Transfer repayment amount from borrower
    (try! (stx-transfer? total-repayment tx-sender (as-contract tx-sender)))

    ;; Update loan status
    (map-set inventory-loans loan-id
      (merge loan {
        status: "repaid",
        repaid-at: (some block-height)
      }))

    ;; Update contract balance
    (var-set contract-balance (+ (var-get contract-balance) total-repayment))

    ;; Update borrower profile
    (let ((profile (unwrap! (map-get? borrower-profiles tx-sender) ERR-NOT-AUTHORIZED)))
      (map-set borrower-profiles tx-sender
        (merge profile {
          total-repaid: (+ (get total-repaid profile) total-repayment),
          active-loans: (- (get active-loans profile) u1),
          credit-score: (if (> (+ (get credit-score profile) u25) u850)
                       u850
                       (+ (get credit-score profile) u25))
        })))

    (print {event: "loan-repaid", loan-id: loan-id, total-amount: total-repayment})
    (ok true)
  )
)

;; Update inventory valuation (by authorized appraiser)
(define-public (update-inventory-value (loan-id uint) (new-value uint))
  (let ((loan (unwrap! (map-get? inventory-loans loan-id) ERR-LOAN-NOT-FOUND)))

    (asserts! (default-to false (map-get? authorized-appraisers tx-sender)) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get status loan) "active") ERR-INVALID-STATUS)

    ;; Update collateral value
    (map-set inventory-loans loan-id
      (merge loan {collateral-value: new-value}))

    ;; Check if loan is now undercollateralized
    (if (is-undercollateralized loan-id)
      (print {event: "liquidation-warning", loan-id: loan-id, new-value: new-value})
      (print {event: "inventory-revalued", loan-id: loan-id, new-value: new-value}))

    (ok true)
  )
)

;; Liquidate undercollateralized loan
(define-public (liquidate-loan (loan-id uint))
  (let ((loan (unwrap! (map-get? inventory-loans loan-id) ERR-LOAN-NOT-FOUND)))

    (asserts! (is-eq (get status loan) "active") ERR-INVALID-STATUS)
    (asserts! (is-undercollateralized loan-id) ERR-LIQUIDATION-THRESHOLD)

    ;; Update loan status
    (map-set inventory-loans loan-id
      (merge loan {
        status: "liquidated",
        liquidated-at: (some block-height)
      }))

    ;; Update borrower profile (penalty for liquidation)
    (let ((profile (unwrap! (map-get? borrower-profiles (get borrower loan)) ERR-NOT-AUTHORIZED)))
      (map-set borrower-profiles (get borrower loan)
        (merge profile {
          active-loans: (- (get active-loans profile) u1),
          default-count: (+ (get default-count profile) u1),
          credit-score: (if (< (- (get credit-score profile) u100) u300)
                       u300
                       (- (get credit-score profile) u100))
        })))

    (print {event: "loan-liquidated", loan-id: loan-id, borrower: (get borrower loan)})
    (ok true)
  )
)

;; Admin function to authorize appraiser
(define-public (authorize-appraiser (appraiser principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (map-set authorized-appraisers appraiser true)
    (print {event: "appraiser-authorized", appraiser: appraiser})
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
(define-read-only (get-loan (loan-id uint))
  (map-get? inventory-loans loan-id)
)

(define-read-only (get-borrower-profile (borrower principal))
  (map-get? borrower-profiles borrower)
)

(define-read-only (calculate-repayment-amount (loan-id uint))
  (match (map-get? inventory-loans loan-id)
    loan (let ((days-elapsed (- block-height (get created-at loan)))
               (interest (calculate-interest (get loan-amount loan) days-elapsed)))
           (some (+ (get loan-amount loan) interest)))
    none
  )
)

(define-read-only (is-authorized-appraiser (appraiser principal))
  (default-to false (map-get? authorized-appraisers appraiser))
)
