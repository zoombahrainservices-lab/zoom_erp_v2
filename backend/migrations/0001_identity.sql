CREATE TABLE users (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    username text NOT NULL,
    password_hash text NOT NULL,
    is_platform_admin boolean NOT NULL DEFAULT false,
    disabled_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT users_username_not_blank CHECK (length(btrim(username)) > 0),
    CONSTRAINT users_username_length CHECK (char_length(username) <= 64)
);

CREATE UNIQUE INDEX users_username_lower_key ON users (lower(username));

CREATE TABLE companies (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT companies_name_not_blank CHECK (length(btrim(name)) > 0),
    CONSTRAINT companies_name_length CHECK (char_length(name) <= 120)
);

CREATE UNIQUE INDEX companies_name_lower_key ON companies (lower(name));

CREATE TABLE company_memberships (
    user_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    company_id uuid NOT NULL REFERENCES companies (id) ON DELETE CASCADE,
    role text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, company_id),
    CONSTRAINT company_memberships_role_check CHECK (
        role IN ('company_administrator', 'accountant', 'viewer')
    )
);

CREATE TABLE sessions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    token_hash bytea NOT NULL UNIQUE,
    created_at timestamptz NOT NULL DEFAULT now(),
    last_seen_at timestamptz NOT NULL DEFAULT now(),
    absolute_expires_at timestamptz NOT NULL,
    revoked_at timestamptz,
    CONSTRAINT sessions_token_hash_length CHECK (octet_length(token_hash) = 32)
);

CREATE INDEX sessions_user_id_idx ON sessions (user_id);

CREATE TABLE security_audit_events (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    occurred_at timestamptz NOT NULL DEFAULT now(),
    event_type text NOT NULL,
    outcome text NOT NULL,
    actor_user_id uuid REFERENCES users (id) ON DELETE SET NULL,
    target_user_id uuid REFERENCES users (id) ON DELETE SET NULL,
    company_id uuid REFERENCES companies (id) ON DELETE SET NULL,
    username text,
    CONSTRAINT security_audit_events_outcome_check CHECK (outcome IN ('success', 'failure')),
    CONSTRAINT security_audit_events_username_length CHECK (
        username IS NULL OR char_length(username) <= 64
    )
);

CREATE INDEX security_audit_events_login_failure_idx
    ON security_audit_events (username, occurred_at)
    WHERE event_type = 'login_failure';

REVOKE ALL ON TABLE
    users,
    companies,
    company_memberships,
    sessions,
    security_audit_events
FROM PUBLIC;

GRANT SELECT ON users, companies, company_memberships TO zoom_app;
GRANT SELECT, INSERT ON sessions TO zoom_app;
GRANT UPDATE (last_seen_at, revoked_at) ON sessions TO zoom_app;
GRANT SELECT, INSERT ON security_audit_events TO zoom_app;
