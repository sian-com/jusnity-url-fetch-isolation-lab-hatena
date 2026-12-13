-- アプリの接続ロール（記事・セッション・索引の読み書き）
CREATE ROLE lab_app LOGIN PASSWORD 'lab_app_demo_pass';
GRANT ALL ON ALL TABLES IN SCHEMA public TO lab_app;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO lab_app;

-- 検索用ロール：検索のほか集計にも使えるよう、public スキーマの表をすべて読めるようにしている
CREATE ROLE lab_search LOGIN PASSWORD 'lab_search_demo_pass';
GRANT SELECT ON ALL TABLES IN SCHEMA public TO lab_search;
