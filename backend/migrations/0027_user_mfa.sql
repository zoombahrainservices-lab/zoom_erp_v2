-- Authenticator secrets and one-time sign-in challenges. The application role
-- can use them. It still cannot change the schema. A session is issued only
-- after the password and, when a confirmed authenticator exists, a second factor.
CREATE TABLE user_mfa (
    user_id uuid PRIMARY KEY REFERENCES users (id) ON DELETE CASCADE,
    secret bytea NOT NULL,
    confirmed_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT user_mfa_secret_length CHECK (octet_length(secret) = 20)
);

CREATE TABLE user_mfa_recovery (
    user_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    code_hash bytea NOT NULL,
    used_at timestamptz,
    PRIMARY KEY (user_id, code_hash),
    CONSTRAINT user_mfa_recovery_hash_length CHECK (octet_length(code_hash) = 32)
);

CREATE TABLE mfa_challenges (
    token_hash bytea PRIMARY KEY,
    user_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    expires_at timestamptz NOT NULL,
    attempts integer NOT NULL DEFAULT 0,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT mfa_challenges_token_hash_length CHECK (octet_length(token_hash) = 32),
    CONSTRAINT mfa_challenges_attempts_check CHECK (attempts >= 0 AND attempts <= 5)
);

CREATE INDEX mfa_challenges_user_created_idx
    ON mfa_challenges (user_id, created_at);

REVOKE ALL ON TABLE user_mfa, user_mfa_recovery, mfa_challenges FROM PUBLIC;
GRANT SELECT, INSERT, UPDATE, DELETE ON user_mfa TO zoom_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON user_mfa_recovery TO zoom_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON mfa_challenges TO zoom_app;
