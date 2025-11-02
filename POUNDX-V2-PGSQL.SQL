
-------------------------------------------------
-- 2. ENUM TYPES (lowercase – matches Java)
-------------------------------------------------
CREATE TYPE transaction_type_enum   AS ENUM ('transfer', 'deposit', 'withdrawal');
CREATE TYPE transaction_mode_enum   AS ENUM ('p2p', 'merchant', 'bank');
CREATE TYPE transaction_status_enum AS ENUM ('pending', 'completed', 'failed', 'reversed');
CREATE TYPE wallet_status_enum      AS ENUM ('active', 'locked', 'closed');

-------------------------------------------------
-- 3. CORE TABLES
-------------------------------------------------
-- Users
CREATE TABLE users (
    user_id        BIGSERIAL PRIMARY KEY,
    username       VARCHAR(50)  UNIQUE NOT NULL,
    email          VARCHAR(255) UNIQUE NOT NULL,
    phone_number   VARCHAR(20)  UNIQUE NOT NULL,
    password_hash  VARCHAR(255) NOT NULL,
    full_name      VARCHAR(255) NOT NULL,
    created_at     TIMESTAMP    DEFAULT CURRENT_TIMESTAMP,
    updated_at     TIMESTAMP    DEFAULT CURRENT_TIMESTAMP
);

-- Wallets
CREATE TABLE wallets (
    wallet_id        BIGSERIAL PRIMARY KEY,
    user_id          BIGINT UNIQUE NOT NULL
                         REFERENCES users(user_id) ON DELETE CASCADE,
    current_balance  DECIMAL(18,4) DEFAULT 0.00 NOT NULL,
    status           wallet_status_enum DEFAULT 'active',
    created_at       TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    updated_at       TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

-- Transactions
CREATE TABLE transactions (
    transaction_id    BIGSERIAL PRIMARY KEY,
    transaction_uuid  VARCHAR(36) UNIQUE NOT NULL,
    sender_user_id    BIGINT NOT NULL REFERENCES users(user_id),
    receiver_user_id  BIGINT NOT NULL REFERENCES users(user_id),
    transaction_type  transaction_type_enum   NOT NULL,
    transaction_mode  transaction_mode_enum   NOT NULL,
    amount            DECIMAL(18,4) NOT NULL CHECK (amount > 0),
    currency          VARCHAR(3)   DEFAULT 'INR',
    transaction_status transaction_status_enum DEFAULT 'pending',
    idempotency_key   VARCHAR(100) UNIQUE NOT NULL,
    description       TEXT,
    created_at        TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

-- Balance history
CREATE TABLE balance_history (
    history_id        BIGSERIAL PRIMARY KEY,
    user_id           BIGINT NOT NULL REFERENCES users(user_id),
    transaction_id    BIGINT NOT NULL REFERENCES transactions(transaction_id),
    balance_before    DECIMAL(18,4) NOT NULL,
    balance_after     DECIMAL(18,4) NOT NULL,
    transaction_amount DECIMAL(18,4) NOT NULL,
    recorded_at       TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

-- Transaction fees
CREATE TABLE transaction_fees (
    fee_id         BIGSERIAL PRIMARY KEY,
    transaction_id BIGINT NOT NULL REFERENCES transactions(transaction_id),
    fee_amount     DECIMAL(18,4) NOT NULL,
    fee_type       VARCHAR(20) NOT NULL,
    created_at     TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

-- Fee rules
CREATE TABLE fee_rules (
    fee_rule_id BIGSERIAL PRIMARY KEY,
    rule_name   VARCHAR(50) UNIQUE NOT NULL,
    fee_type    VARCHAR(20) NOT NULL
                    CHECK (fee_type IN ('PERCENTAGE','FIXED')),
    fee_value   DECIMAL(10,4) NOT NULL,
    is_active   BOOLEAN DEFAULT TRUE,
    created_at  TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

-- Audit logs
CREATE TABLE audit_logs (
    audit_id      BIGSERIAL PRIMARY KEY,
    entity_type   VARCHAR(50) NOT NULL,
    entity_id     BIGINT,
    action        VARCHAR(50) NOT NULL,
    performed_by  VARCHAR(100),
    created_at    TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

-------------------------------------------------
-- 4. INDEXES (speed)
-------------------------------------------------
CREATE INDEX idx_tx_sender    ON transactions(sender_user_id);
CREATE INDEX idx_tx_receiver  ON transactions(receiver_user_id);
CREATE INDEX idx_tx_status    ON transactions(transaction_status);
CREATE INDEX idx_hist_user    ON balance_history(user_id);

-------------------------------------------------
-- 5. FUNCTIONS & TRIGGERS
-------------------------------------------------
-- Auto‑update timestamp columns
CREATE OR REPLACE FUNCTION update_updated_at()
RETURNS TRIGGER AS $$
BEGIN
    NEW.updated_at = NOW();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- Attach to users & wallets
DROP TRIGGER IF EXISTS trg_users_upd   ON users;
CREATE TRIGGER trg_users_upd
    BEFORE UPDATE ON users
    FOR EACH ROW EXECUTE FUNCTION update_updated_at();

DROP TRIGGER IF EXISTS trg_wallets_upd ON wallets;
CREATE TRIGGER trg_wallets_upd
    BEFORE UPDATE ON wallets
    FOR EACH ROW EXECUTE FUNCTION update_updated_at();

-- MAIN TRANSACTION PROCESSING TRIGGER
CREATE OR REPLACE FUNCTION fn_process_transaction()
RETURNS TRIGGER AS $$
DECLARE
    sender_rec   RECORD;
    receiver_rec RECORD;
    fee_pct      DECIMAL(18,4) := 0;
    fee_amt      DECIMAL(18,4);
    net_amt      DECIMAL(18,4);
BEGIN
    -----------------------------------------------------------------
    -- Only act on completed P2P transfers
    -----------------------------------------------------------------
    IF NEW.transaction_status <> 'completed'
       OR NEW.transaction_type   <> 'transfer'
       OR NEW.transaction_mode   <> 'p2p' THEN
        RETURN NEW;
    END IF;

    -----------------------------------------------------------------
    -- Lock sender / receiver rows
    -----------------------------------------------------------------
    SELECT * INTO sender_rec   FROM wallets WHERE user_id = NEW.sender_user_id   FOR UPDATE;
    SELECT * INTO receiver_rec FROM wallets WHERE user_id = NEW.receiver_user_id FOR UPDATE;

    -----------------------------------------------------------------
    -- Get fee % (default rule = "P2P Fee")
    -----------------------------------------------------------------
    SELECT fee_value INTO fee_pct
    FROM fee_rules
    WHERE rule_name = 'P2P Fee' AND is_active = TRUE;

    fee_pct := COALESCE(fee_pct, 0);
    fee_amt := NEW.amount * fee_pct / 100;
    net_amt := NEW.amount - fee_amt;

    -----------------------------------------------------------------
    -- Update sender wallet
    -----------------------------------------------------------------
    UPDATE wallets
    SET current_balance = current_balance - NEW.amount
    WHERE user_id = NEW.sender_user_id;

    -----------------------------------------------------------------
    -- Update receiver wallet
    -----------------------------------------------------------------
    UPDATE wallets
    SET current_balance = current_balance + net_amt
    WHERE user_id = NEW.receiver_user_id;

    -----------------------------------------------------------------
    -- Record fee (if any)
    -----------------------------------------------------------------
    IF fee_amt > 0 THEN
        INSERT INTO transaction_fees (transaction_id, fee_amount, fee_type)
        VALUES (NEW.transaction_id, fee_amt, 'PERCENTAGE');
    END IF;

    -----------------------------------------------------------------
    -- Balance history
    -----------------------------------------------------------------
    INSERT INTO balance_history (user_id, transaction_id, balance_before, balance_after, transaction_amount, recorded_at)
    VALUES
        (NEW.sender_user_id,   NEW.transaction_id, sender_rec.current_balance,
         sender_rec.current_balance - NEW.amount, -NEW.amount, NOW()),
        (NEW.receiver_user_id, NEW.transaction_id, receiver_rec.current_balance,
         receiver_rec.current_balance + net_amt, net_amt, NOW());

    -----------------------------------------------------------------
    -- Audit
    -----------------------------------------------------------------
    INSERT INTO audit_logs (entity_type, entity_id, action, performed_by)
    SELECT 'transaction', NEW.transaction_id, 'TRANSFER', username
    FROM users WHERE user_id = NEW.sender_user_id;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- Attach trigger
DROP TRIGGER IF EXISTS trg_process_transaction ON transactions;
CREATE TRIGGER trg_process_transaction
    AFTER INSERT OR UPDATE OF transaction_status ON transactions
    FOR EACH ROW
    WHEN (NEW.transaction_status = 'completed')
    EXECUTE FUNCTION fn_process_transaction();

-------------------------------------------------
-- 6. SEED DATA
-------------------------------------------------
-- Default 1 % P2P fee
INSERT INTO fee_rules (rule_name, fee_type, fee_value, is_active)
VALUES ('P2P Fee', 'PERCENTAGE', 1.0, TRUE)
ON CONFLICT (rule_name) DO NOTHING;

-- Sample users (passwords are plain‑text for demo – hash in real app)
INSERT INTO users (username, email, phone_number, password_hash, full_name)
VALUES
    ('Harshal', 'harshal@example.com', '9876543210', 'Harshal@123', 'Harshal VT'),
    ('krishna', 'krishna@example.com', '9876543211', 'krishna@123', 'Krishna Kumar'),
    ('arjun',   'arjun@example.com',   '9876543212', 'arjun@123',   'Arjun Singh')
ON CONFLICT (username) DO NOTHING;

-- Give every user a wallet with 100 INR
INSERT INTO wallets (user_id, current_balance)
SELECT user_id, 100.00 FROM users
ON CONFLICT (user_id) DO NOTHING;

-------------------------------------------------
-- DONE!
-- Connect from Java:
--   URL = jdbc:postgresql://localhost:5432/poundX-db2
-------------------------------------------------