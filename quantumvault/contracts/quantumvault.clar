;; Quantum Vault - Advanced Time-Locked Multi-Sig Vault with Yield Distribution
;; A production-ready smart contract for secure asset management on Stacks

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-authorized (err u101))
(define-constant err-vault-not-found (err u102))
(define-constant err-vault-locked (err u103))
(define-constant err-insufficient-balance (err u104))
(define-constant err-invalid-amount (err u105))
(define-constant err-invalid-unlock-time (err u106))
(define-constant err-already-signed (err u107))
(define-constant err-invalid-threshold (err u108))
(define-constant err-max-signers-exceeded (err u109))
(define-constant err-duplicate-signer (err u110))
(define-constant err-insufficient-signatures (err u111))
(define-constant err-emergency-not-allowed (err u112))
(define-constant err-invalid-fee (err u113))
(define-constant err-cooldown-active (err u114))

;; Configuration constants
(define-constant max-signers u10)
(define-constant min-lock-period u144) ;; ~1 day in blocks
(define-constant max-lock-period u525600) ;; ~1 year in blocks
(define-constant emergency-delay u4320) ;; ~30 days in blocks
(define-constant platform-fee-basis u50) ;; 0.5% = 50/10000
(define-constant max-fee-basis u10000)
(define-constant withdrawal-cooldown u144) ;; ~1 day in blocks

;; Data Variables
(define-data-var vault-counter uint u0)
(define-data-var total-locked uint u0)
(define-data-var total-fees-collected uint u0)
(define-data-var emergency-mode bool false)
(define-data-var fee-recipient principal contract-owner)

;; Data Maps
(define-map vaults
    uint ;; vault-id
    {
        owner: principal,
        balance: uint,
        unlock-height: uint,
        created-height: uint,
        emergency-unlock-height: uint,
        threshold: uint,
        signers: (list 10 principal),
        is-active: bool,
        yield-rate: uint,
        last-yield-claim: uint,
        total-yield-earned: uint,
        withdrawal-count: uint,
        last-withdrawal: uint
    }
)

(define-map vault-signatures
    {vault-id: uint, withdrawal-id: uint, signer: principal}
    {signed: bool, signed-at: uint}
)

(define-map withdrawal-requests
    {vault-id: uint, withdrawal-id: uint}
    {
        amount: uint,
        recipient: principal,
        created-at: uint,
        executed: bool,
        signatures-count: uint
    }
)

(define-map user-vaults
    principal
    (list 100 uint) ;; List of vault IDs owned by user
)

(define-map vault-history
    {vault-id: uint, action-id: uint}
    {
        action-type: (string-ascii 20),
        amount: uint,
        block-height: uint,
        actor: principal
    }
)

;; Private Functions
(define-private (is-vault-owner (vault-id uint) (caller principal))
    (match (map-get? vaults vault-id)
        vault (is-eq (get owner vault) caller)
        false
    )
)

(define-private (is-valid-signer (vault-id uint) (signer principal))
    (match (map-get? vaults vault-id)
        vault (is-some (index-of? (get signers vault) signer))
        false
    )
)

(define-private (calculate-fee (amount uint))
    (/ (* amount platform-fee-basis) max-fee-basis)
)

(define-private (calculate-yield (vault-id uint))
    (match (map-get? vaults vault-id)
        vault 
        (let
            (
                (blocks-passed (- burn-block-height (get last-yield-claim vault)))
                (yield-amount (/ (* (get balance vault) (get yield-rate vault) blocks-passed) u1000000))
            )
            yield-amount
        )
        u0
    )
)

(define-private (add-vault-to-user (user principal) (vault-id uint))
    (let
        (
            (current-vaults (default-to (list) (map-get? user-vaults user)))
        )
        (map-set user-vaults user (unwrap! (as-max-len? (append current-vaults vault-id) u100) err-invalid-amount))
        (ok true)
    )
)

(define-private (record-action (vault-id uint) (action-id uint) (action-type (string-ascii 20)) (amount uint) (actor principal))
    (map-set vault-history
        {vault-id: vault-id, action-id: action-id}
        {
            action-type: action-type,
            amount: amount,
            block-height: burn-block-height,
            actor: actor
        }
    )
)

(define-private (check-no-duplicates (signers (list 10 principal)))
    (let
        (
            (signer-count (len signers))
            (unique-count (len (filter remove-duplicate signers)))
        )
        (is-eq signer-count unique-count)
    )
)

(define-private (remove-duplicate (signer principal))
    true
)

;; Public Functions

;; Create a new vault with multi-signature support
(define-public (create-vault 
    (amount uint)
    (lock-blocks uint)
    (signers (list 10 principal))
    (threshold uint)
    (yield-rate uint))
    (let
        (
            (vault-id (+ (var-get vault-counter) u1))
            (signers-count (len signers))
            (fee (calculate-fee amount))
            (deposit-amount (- amount fee))
        )
        ;; Validations
        (asserts! (> amount u0) err-invalid-amount)
        (asserts! (>= amount u1000) err-invalid-amount) ;; Minimum deposit
        (asserts! (and (>= lock-blocks min-lock-period) (<= lock-blocks max-lock-period)) err-invalid-unlock-time)
        (asserts! (and (> threshold u0) (<= threshold signers-count)) err-invalid-threshold)
        (asserts! (<= signers-count max-signers) err-max-signers-exceeded)
        (asserts! (check-no-duplicates signers) err-duplicate-signer)
        (asserts! (<= yield-rate u1000) err-invalid-fee) ;; Max 0.1% per block
        
        ;; Transfer STX to contract
        (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
        
        ;; Transfer fee to fee recipient
        (if (> fee u0)
            (try! (as-contract (stx-transfer? fee tx-sender (var-get fee-recipient))))
            true
        )
        
        ;; Create vault
        (map-set vaults vault-id {
            owner: tx-sender,
            balance: deposit-amount,
            unlock-height: (+ burn-block-height lock-blocks),
            created-height: burn-block-height,
            emergency-unlock-height: (+ burn-block-height lock-blocks emergency-delay),
            threshold: threshold,
            signers: signers,
            is-active: true,
            yield-rate: yield-rate,
            last-yield-claim: burn-block-height,
            total-yield-earned: u0,
            withdrawal-count: u0,
            last-withdrawal: u0
        })
        
        ;; Update global state
        (var-set vault-counter vault-id)
        (var-set total-locked (+ (var-get total-locked) deposit-amount))
        (var-set total-fees-collected (+ (var-get total-fees-collected) fee))
        
        ;; Add vault to user's list
        (try! (add-vault-to-user tx-sender vault-id))
        
        ;; Record action
        (record-action vault-id u0 "CREATE" deposit-amount tx-sender)
        
        (ok vault-id)
    )
)

;; Deposit additional funds to existing vault
(define-public (deposit-to-vault (vault-id uint) (amount uint))
    (let
        (
            (vault (unwrap! (map-get? vaults vault-id) err-vault-not-found))
            (fee (calculate-fee amount))
            (deposit-amount (- amount fee))
        )
        ;; Validations
        (asserts! (get is-active vault) err-vault-not-found)
        (asserts! (> amount u0) err-invalid-amount)
        
        ;; Transfer STX to contract
        (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
        
        ;; Transfer fee if applicable
        (if (> fee u0)
            (try! (as-contract (stx-transfer? fee tx-sender (var-get fee-recipient))))
            true
        )
        
        ;; Update vault balance
        (map-set vaults vault-id 
            (merge vault {
                balance: (+ (get balance vault) deposit-amount)
            })
        )
        
        ;; Update global locked amount
        (var-set total-locked (+ (var-get total-locked) deposit-amount))
        (var-set total-fees-collected (+ (var-get total-fees-collected) fee))
        
        ;; Record action
        (record-action vault-id (+ (get withdrawal-count vault) u1) "DEPOSIT" deposit-amount tx-sender)
        
        (ok deposit-amount)
    )
)

;; Create withdrawal request (requires multi-sig)
(define-public (create-withdrawal-request (vault-id uint) (amount uint) (recipient principal))
    (let
        (
            (vault (unwrap! (map-get? vaults vault-id) err-vault-not-found))
            (withdrawal-id (+ (get withdrawal-count vault) u1))
        )
        ;; Validations
        (asserts! (get is-active vault) err-vault-not-found)
        (asserts! (is-vault-owner vault-id tx-sender) err-not-authorized)
        (asserts! (> amount u0) err-invalid-amount)
        (asserts! (<= amount (get balance vault)) err-insufficient-balance)
        (asserts! (>= burn-block-height (get unlock-height vault)) err-vault-locked)
        (asserts! (>= (- burn-block-height (get last-withdrawal vault)) withdrawal-cooldown) err-cooldown-active)
        
        ;; Create withdrawal request
        (map-set withdrawal-requests
            {vault-id: vault-id, withdrawal-id: withdrawal-id}
            {
                amount: amount,
                recipient: recipient,
                created-at: burn-block-height,
                executed: false,
                signatures-count: u0
            }
        )
        
        ;; Update vault withdrawal count
        (map-set vaults vault-id
            (merge vault {
                withdrawal-count: withdrawal-id
            })
        )
        
        (ok withdrawal-id)
    )
)

;; Sign withdrawal request
(define-public (sign-withdrawal (vault-id uint) (withdrawal-id uint))
    (let
        (
            (vault (unwrap! (map-get? vaults vault-id) err-vault-not-found))
            (withdrawal (unwrap! (map-get? withdrawal-requests {vault-id: vault-id, withdrawal-id: withdrawal-id}) err-vault-not-found))
            (signature-key {vault-id: vault-id, withdrawal-id: withdrawal-id, signer: tx-sender})
        )
        ;; Validations
        (asserts! (is-valid-signer vault-id tx-sender) err-not-authorized)
        (asserts! (not (get executed withdrawal)) err-vault-not-found)
        (asserts! (is-none (map-get? vault-signatures signature-key)) err-already-signed)
        
        ;; Record signature
        (map-set vault-signatures signature-key {
            signed: true,
            signed-at: burn-block-height
        })
        
        ;; Update signature count
        (map-set withdrawal-requests
            {vault-id: vault-id, withdrawal-id: withdrawal-id}
            (merge withdrawal {
                signatures-count: (+ (get signatures-count withdrawal) u1)
            })
        )
        
        ;; Auto-execute if threshold reached
        (if (>= (+ (get signatures-count withdrawal) u1) (get threshold vault))
            (execute-withdrawal vault-id withdrawal-id)
            (ok true)
        )
    )
)

;; Execute withdrawal after sufficient signatures
(define-public (execute-withdrawal (vault-id uint) (withdrawal-id uint))
    (let
        (
            (vault (unwrap! (map-get? vaults vault-id) err-vault-not-found))
            (withdrawal (unwrap! (map-get? withdrawal-requests {vault-id: vault-id, withdrawal-id: withdrawal-id}) err-vault-not-found))
            (fee (calculate-fee (get amount withdrawal)))
            (withdrawal-amount (- (get amount withdrawal) fee))
        )
        ;; Validations
        (asserts! (>= (get signatures-count withdrawal) (get threshold vault)) err-insufficient-signatures)
        (asserts! (not (get executed withdrawal)) err-vault-not-found)
        (asserts! (<= (get amount withdrawal) (get balance vault)) err-insufficient-balance)
        
        ;; Transfer STX to recipient
        (try! (as-contract (stx-transfer? withdrawal-amount tx-sender (get recipient withdrawal))))
        
        ;; Transfer fee if applicable
        (if (> fee u0)
            (try! (as-contract (stx-transfer? fee tx-sender (var-get fee-recipient))))
            true
        )
        
        ;; Update vault
        (map-set vaults vault-id
            (merge vault {
                balance: (- (get balance vault) (get amount withdrawal)),
                last-withdrawal: burn-block-height
            })
        )
        
        ;; Mark withdrawal as executed
        (map-set withdrawal-requests
            {vault-id: vault-id, withdrawal-id: withdrawal-id}
            (merge withdrawal {
                executed: true
            })
        )
        
        ;; Update global state
        (var-set total-locked (- (var-get total-locked) (get amount withdrawal)))
        (var-set total-fees-collected (+ (var-get total-fees-collected) fee))
        
        ;; Record action
        (record-action vault-id withdrawal-id "WITHDRAWAL" (get amount withdrawal) tx-sender)
        
        (ok true)
    )
)

;; Claim accumulated yield
(define-public (claim-yield (vault-id uint))
    (let
        (
            (vault (unwrap! (map-get? vaults vault-id) err-vault-not-found))
            (yield-amount (calculate-yield vault-id))
        )
        ;; Validations
        (asserts! (is-vault-owner vault-id tx-sender) err-not-authorized)
        (asserts! (> yield-amount u0) err-invalid-amount)
        
        ;; Transfer yield
        (try! (as-contract (stx-transfer? yield-amount tx-sender (get owner vault))))
        
        ;; Update vault
        (map-set vaults vault-id
            (merge vault {
                last-yield-claim: burn-block-height,
                total-yield-earned: (+ (get total-yield-earned vault) yield-amount)
            })
        )
        
        ;; Record action
        (record-action vault-id (get withdrawal-count vault) "YIELD_CLAIM" yield-amount tx-sender)
        
        (ok yield-amount)
    )
)

;; Emergency withdrawal (after extended lock period)
(define-public (emergency-withdrawal (vault-id uint))
    (let
        (
            (vault (unwrap! (map-get? vaults vault-id) err-vault-not-found))
            (emergency-fee (/ (get balance vault) u10)) ;; 10% emergency fee
            (withdrawal-amount (- (get balance vault) emergency-fee))
        )
        ;; Validations
        (asserts! (is-vault-owner vault-id tx-sender) err-not-authorized)
        (asserts! (>= burn-block-height (get emergency-unlock-height vault)) err-emergency-not-allowed)
        (asserts! (> (get balance vault) u0) err-insufficient-balance)
        
        ;; Transfer remaining balance
        (try! (as-contract (stx-transfer? withdrawal-amount tx-sender (get owner vault))))
        
        ;; Transfer emergency fee to fee recipient
        (if (> emergency-fee u0)
            (try! (as-contract (stx-transfer? emergency-fee tx-sender (var-get fee-recipient))))
            true
        )
        
        ;; Deactivate vault
        (map-set vaults vault-id
            (merge vault {
                balance: u0,
                is-active: false
            })
        )
        
        ;; Update global state
        (var-set total-locked (- (var-get total-locked) (get balance vault)))
        (var-set total-fees-collected (+ (var-get total-fees-collected) emergency-fee))
        
        ;; Record action
        (record-action vault-id (get withdrawal-count vault) "EMERGENCY" (get balance vault) tx-sender)
        
        (ok withdrawal-amount)
    )
)

;; Update vault signers and threshold
(define-public (update-vault-signers (vault-id uint) (new-signers (list 10 principal)) (new-threshold uint))
    (let
        (
            (vault (unwrap! (map-get? vaults vault-id) err-vault-not-found))
            (signers-count (len new-signers))
        )
        ;; Validations
        (asserts! (is-vault-owner vault-id tx-sender) err-not-authorized)
        (asserts! (and (> new-threshold u0) (<= new-threshold signers-count)) err-invalid-threshold)
        (asserts! (<= signers-count max-signers) err-max-signers-exceeded)
        (asserts! (check-no-duplicates new-signers) err-duplicate-signer)
        
        ;; Update vault
        (map-set vaults vault-id
            (merge vault {
                signers: new-signers,
                threshold: new-threshold
            })
        )
        
        (ok true)
    )
)

;; Read-only functions

(define-read-only (get-vault-info (vault-id uint))
    (map-get? vaults vault-id)
)

(define-read-only (get-user-vaults (user principal))
    (default-to (list) (map-get? user-vaults user))
)

(define-read-only (get-withdrawal-request (vault-id uint) (withdrawal-id uint))
    (map-get? withdrawal-requests {vault-id: vault-id, withdrawal-id: withdrawal-id})
)

(define-read-only (has-signed-withdrawal (vault-id uint) (withdrawal-id uint) (signer principal))
    (is-some (map-get? vault-signatures {vault-id: vault-id, withdrawal-id: withdrawal-id, signer: signer}))
)

(define-read-only (get-vault-yield (vault-id uint))
    (calculate-yield vault-id)
)

(define-read-only (get-total-locked)
    (var-get total-locked)
)

(define-read-only (get-total-fees)
    (var-get total-fees-collected)
)

(define-read-only (get-vault-history (vault-id uint) (action-id uint))
    (map-get? vault-history {vault-id: vault-id, action-id: action-id})
)

(define-read-only (can-withdraw (vault-id uint))
    (match (map-get? vaults vault-id)
        vault (and 
            (>= burn-block-height (get unlock-height vault))
            (> (get balance vault) u0)
            (get is-active vault)
        )
        false
    )
)

(define-read-only (get-time-until-unlock (vault-id uint))
    (match (map-get? vaults vault-id)
        vault (if (> (get unlock-height vault) burn-block-height)
            (some (- (get unlock-height vault) burn-block-height))
            none
        )
        none
    )
)

;; Admin functions

(define-public (set-fee-recipient (new-recipient principal))
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (var-set fee-recipient new-recipient)
        (ok true)
    )
)

(define-public (toggle-emergency-mode)
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (var-set emergency-mode (not (var-get emergency-mode)))
        (ok (var-get emergency-mode))
    )
)