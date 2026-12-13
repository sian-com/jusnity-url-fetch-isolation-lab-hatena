-- 既定の PUBLIC への権限を外し、ロールごとに必要な操作だけを与える
REVOKE ALL ON SCHEMA public FROM PUBLIC;

-- アプリの接続ロール：機能に要る表と操作だけ。監査ログは追記（INSERT）だけで、読めず・消せず・書き換えられない
CREATE ROLE lab_app LOGIN PASSWORD 'lab_app_demo_pass' NOSUPERUSER NOCREATEDB NOCREATEROLE;
GRANT USAGE ON SCHEMA public TO lab_app;
GRANT SELECT ON lab_users TO lab_app;
GRANT SELECT, INSERT, DELETE ON lab_sessions TO lab_app;
GRANT SELECT, INSERT, UPDATE ON lab_articles TO lab_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON lab_search_documents TO lab_app;
GRANT SELECT, INSERT, DELETE ON lab_staff_confirmations TO lab_app;
GRANT INSERT ON lab_staff_audit_logs TO lab_app;
GRANT USAGE ON SEQUENCE lab_articles_article_id_seq, lab_staff_audit_logs_log_id_seq TO lab_app;

-- 検索用ロール：索引の3列を読むことだけ（記事の表・利用者・セッションは読めない）
CREATE ROLE lab_search LOGIN PASSWORD 'lab_search_demo_pass' NOSUPERUSER NOCREATEDB NOCREATEROLE;
GRANT USAGE ON SCHEMA public TO lab_search;
GRANT SELECT (article_id, title, body) ON lab_search_documents TO lab_search;
