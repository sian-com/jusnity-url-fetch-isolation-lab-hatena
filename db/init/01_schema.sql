-- 教材用の架空サービス「Lab Press」の表。データはすべて架空。
CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE TABLE lab_users (
    user_id       serial PRIMARY KEY,
    login_id      text NOT NULL UNIQUE,
    display_name  text NOT NULL,
    email         text NOT NULL,
    role          text NOT NULL CHECK (role IN ('reader', 'author', 'staff')),
    password_hash text NOT NULL,
    otp_key       text
);

CREATE TABLE lab_sessions (
    session_id text PRIMARY KEY,
    user_id    integer NOT NULL REFERENCES lab_users (user_id),
    created_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz NOT NULL
);

CREATE TABLE lab_articles (
    article_id serial PRIMARY KEY,
    author_id  integer NOT NULL REFERENCES lab_users (user_id),
    title      text NOT NULL,
    body       text NOT NULL,
    status     text NOT NULL CHECK (status IN ('draft', 'published', 'hidden')),
    deleted_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now()
);

-- 検索用の索引（記事の写し）
CREATE TABLE lab_search_documents (
    article_id integer PRIMARY KEY,
    title      text NOT NULL,
    body       text NOT NULL,
    indexed_at timestamptz NOT NULL DEFAULT now()
);

-- 従業員の追加の確認（ワンタイムコード）に成功したことを示す記録
CREATE TABLE lab_staff_confirmations (
    token_hash text PRIMARY KEY,
    session_id text NOT NULL REFERENCES lab_sessions (session_id) ON DELETE CASCADE,
    user_id    integer NOT NULL REFERENCES lab_users (user_id),
    expires_at timestamptz NOT NULL
);

-- 従業員向け管理 API の監査ログ
CREATE TABLE lab_staff_audit_logs (
    log_id        bigserial PRIMARY KEY,
    created_at    timestamptz NOT NULL DEFAULT now(),
    actor_user_id integer,
    peer_ip       text,
    forwarded_for text,
    action        text NOT NULL,
    target_ref    text,
    decision      text NOT NULL
);
