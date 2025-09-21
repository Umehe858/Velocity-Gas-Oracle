;; Velocity Gas Oracle - Dynamic Gas Price Discovery Protocol

;; Constants
(define-constant ORACLE-AUTHORITY tx-sender)
(define-constant ERR-UNAUTHORIZED-OPERATION (err u100))
(define-constant ERR-INVALID-GAS-PRICE (err u101))
(define-constant ERR-STALE-PRICE-DATA (err u102))
(define-constant ERR-INSUFFICIENT-HISTORY (err u103))
(define-constant ERR-ORACLE-INACTIVE (err u104))
(define-constant ERR-PRICE-DEVIATION-EXCEEDED (err u105))
(define-constant ERR-INVALID-NETWORK-ID (err u106))
(define-constant MAX-PRICE-DEVIATION u5000) ;; 50% max deviation
(define-constant PRICE-FRESHNESS-THRESHOLD u144) ;; ~24 hours in blocks
(define-constant MINIMUM-PRICE-HISTORY u10)
(define-constant MAXIMUM-GAS-PRICE u100000000) ;; 1 STX in microSTX

;; Oracle state variables
(define-data-var current-base-fee uint u1000)
(define-data-var current-priority-fee uint u500)
(define-data-var last-update-block uint u0)
(define-data-var oracle-status bool true)
(define-data-var total-price-updates uint u0)
(define-data-var network-congestion-level uint u1) ;; 1-5 scale

;; Historical data tracking
(define-data-var price-history-index uint u0)
(define-map price-history-log uint {base-fee: uint, priority-fee: uint, block-height: uint, timestamp: uint})
(define-map network-metrics uint {avg-block-time: uint, tx-volume: uint, congestion-score: uint})

;; Validator and fee estimator maps
(define-map authorized-validators principal bool)
(define-map fee-tier-estimates uint {low: uint, standard: uint, fast: uint, instant: uint})

;; Read-only functions
(define-read-only (get-current-gas-prices)
  {
    base-fee: (var-get current-base-fee),
    priority-fee: (var-get current-priority-fee),
    last-update: (var-get last-update-block),
    network-congestion: (var-get network-congestion-level)
  }
)

(define-read-only (get-recommended-fee-tier (urgency-level uint))
  (let (
    (base-fee (var-get current-base-fee))
    (priority-fee (var-get current-priority-fee))
    (congestion-multiplier (var-get network-congestion-level))
  )
    (if (is-eq urgency-level u1)
        {total-fee: (+ base-fee (/ priority-fee u4)), tier: "economy"}
        (if (is-eq urgency-level u2)
            {total-fee: (+ base-fee (/ priority-fee u2)), tier: "standard"}
            (if (is-eq urgency-level u3)
                {total-fee: (+ base-fee priority-fee), tier: "fast"}
                (if (is-eq urgency-level u4)
                    {total-fee: (+ base-fee (* priority-fee u2)), tier: "instant"}
                    {total-fee: (+ base-fee priority-fee), tier: "standard"}
                )
            )
        )
    )
  )
)

(define-read-only (get-price-history (entries uint))
  (let (
    (current-index (var-get price-history-index))
    (start-index (if (>= current-index entries) (- current-index entries) u0))
  )
    (map get-historical-entry (list start-index (+ start-index u1) (+ start-index u2) (+ start-index u3) (+ start-index u4)))
  )
)

(define-read-only (get-network-health)
  {
    oracle-active: (var-get oracle-status),
    last-update-block: (var-get last-update-block),
    total-updates: (var-get total-price-updates),
    price-freshness: (- block-height (var-get last-update-block)),
    congestion-level: (var-get network-congestion-level)
  }
)

(define-read-only (estimate-transaction-cost (gas-limit uint) (urgency uint))
  (let (
    (recommended-fee (get-recommended-fee-tier urgency))
    (total-fee-per-unit (get total-fee recommended-fee))
  )
    (* gas-limit total-fee-per-unit)
  )
)

;; Private helper functions
(define-private (get-historical-entry (index uint))
  (default-to 
    {base-fee: u0, priority-fee: u0, block-height: u0, timestamp: u0}
    (map-get? price-history-log index)
  )
)

(define-private (validate-price-deviation (new-base-fee uint) (new-priority-fee uint))
  (let (
    (current-base (var-get current-base-fee))
    (current-priority (var-get current-priority-fee))
    (base-deviation (if (> new-base-fee current-base) 
                       (/ (* (- new-base-fee current-base) u10000) current-base)
                       (/ (* (- current-base new-base-fee) u10000) current-base)))
    (priority-deviation (if (> new-priority-fee current-priority) 
                           (/ (* (- new-priority-fee current-priority) u10000) current-priority)
                           (/ (* (- current-priority new-priority-fee) u10000) current-priority)))
  )
    (and (<= base-deviation MAX-PRICE-DEVIATION) (<= priority-deviation MAX-PRICE-DEVIATION))
  )
)

(define-private (calculate-congestion-level (tx-volume uint) (avg-block-time uint))
  (if (and (> tx-volume u1000) (> avg-block-time u12))
      u5 ;; High congestion
      (if (and (> tx-volume u750) (> avg-block-time u10))
          u4 ;; Medium-high
          (if (and (> tx-volume u500) (> avg-block-time u8))
              u3 ;; Medium
              (if (and (> tx-volume u250) (> avg-block-time u6))
                  u2 ;; Low-medium
                  u1 ;; Low congestion
              )
          )
      )
  )
)

(define-private (store-price-history (base-fee uint) (priority-fee uint))
  (let (
    (current-index (var-get price-history-index))
    (next-index (+ current-index u1))
  )
    (map-set price-history-log current-index {
      base-fee: base-fee,
      priority-fee: priority-fee,
      block-height: block-height,
      timestamp: block-height ;; Using block-height as timestamp proxy
    })
    (var-set price-history-index next-index)
    true
  )
)

;; Administrative functions
(define-public (update-gas-prices (new-base-fee uint) (new-priority-fee uint) (tx-volume uint) (avg-block-time uint))
  (begin
    (asserts! (var-get oracle-status) ERR-ORACLE-INACTIVE)
    (asserts! (default-to false (map-get? authorized-validators tx-sender)) ERR-UNAUTHORIZED-OPERATION)
    (asserts! (and (> new-base-fee u0) (<= new-base-fee MAXIMUM-GAS-PRICE)) ERR-INVALID-GAS-PRICE)
    (asserts! (and (> new-priority-fee u0) (<= new-priority-fee MAXIMUM-GAS-PRICE)) ERR-INVALID-GAS-PRICE)
    (asserts! (validate-price-deviation new-base-fee new-priority-fee) ERR-PRICE-DEVIATION-EXCEEDED)
    
    ;; Update core price data
    (var-set current-base-fee new-base-fee)
    (var-set current-priority-fee new-priority-fee)
    (var-set last-update-block block-height)
    (var-set total-price-updates (+ (var-get total-price-updates) u1))
    
    ;; Calculate and update congestion level
    (let (
      (congestion-level (calculate-congestion-level tx-volume avg-block-time))
    )
      (var-set network-congestion-level congestion-level)
      
      ;; Store network metrics
      (map-set network-metrics block-height {
        avg-block-time: avg-block-time,
        tx-volume: tx-volume,
        congestion-score: congestion-level
      })
      
      ;; Store price history
      (store-price-history new-base-fee new-priority-fee)
      (ok true)
    )
  )
)

(define-public (add-validator (validator principal))
  (begin
    (asserts! (is-eq tx-sender ORACLE-AUTHORITY) ERR-UNAUTHORIZED-OPERATION)
    (map-set authorized-validators validator true)
    (ok true)
  )
)

(define-public (remove-validator (validator principal))
  (begin
    (asserts! (is-eq tx-sender ORACLE-AUTHORITY) ERR-UNAUTHORIZED-OPERATION)
    (map-set authorized-validators validator false)
    (ok true)
  )
)

(define-public (set-oracle-status (active bool))
  (begin
    (asserts! (is-eq tx-sender ORACLE-AUTHORITY) ERR-UNAUTHORIZED-OPERATION)
    (var-set oracle-status active)
    (ok active)
  )
)

(define-public (emergency-price-update (emergency-base-fee uint) (emergency-priority-fee uint))
  (begin
    (asserts! (is-eq tx-sender ORACLE-AUTHORITY) ERR-UNAUTHORIZED-OPERATION)
    (asserts! (and (> emergency-base-fee u0) (<= emergency-base-fee MAXIMUM-GAS-PRICE)) ERR-INVALID-GAS-PRICE)
    (asserts! (and (> emergency-priority-fee u0) (<= emergency-priority-fee MAXIMUM-GAS-PRICE)) ERR-INVALID-GAS-PRICE)
    
    (var-set current-base-fee emergency-base-fee)
    (var-set current-priority-fee emergency-priority-fee)
    (var-set last-update-block block-height)
    (var-set network-congestion-level u5) ;; Set to high congestion during emergency
    
    (store-price-history emergency-base-fee emergency-priority-fee)
    (ok true)
  )
)

;; Public utility functions
(define-public (validate-price-freshness)
  (let (
    (blocks-since-update (- block-height (var-get last-update-block)))
  )
    (if (<= blocks-since-update PRICE-FRESHNESS-THRESHOLD)
        (ok true)
        ERR-STALE-PRICE-DATA)
  )
)

(define-public (get-validator-status (validator principal))
  (ok (default-to false (map-get? authorized-validators validator)))
)

;; Protocol initialization
(begin
  (var-set current-base-fee u1000)
  (var-set current-priority-fee u500)
  (var-set last-update-block block-height)
  (var-set oracle-status true)
  (var-set total-price-updates u0)
  (var-set network-congestion-level u1)
  (var-set price-history-index u0)
  (map-set authorized-validators ORACLE-AUTHORITY true)
)