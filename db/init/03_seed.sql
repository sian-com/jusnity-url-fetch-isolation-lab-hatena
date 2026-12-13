-- 架空の利用者（パスワードは教材用の固定値。DB には bcrypt のハッシュで保存する）
INSERT INTO lab_users (login_id, display_name, email, role, password_hash, otp_key) VALUES
  ('author_yamada', '山田 太郎', 'taro.yamada@example.com',  'author', crypt('demo-pass-yamada', gen_salt('bf', 8)), NULL),
  ('author_kato',   '加藤 健',   'ken.kato@example.com',     'author', crypt('demo-pass-kato',   gen_salt('bf', 8)), NULL),
  ('author_ito',    '伊藤 美咲', 'misaki.ito@example.com',   'author', crypt('demo-pass-ito',    gen_salt('bf', 8)), NULL),
  ('reader_sato',   '佐藤 花子', 'hanako.sato@example.com',  'reader', crypt('demo-pass-sato',   gen_salt('bf', 8)), NULL),
  ('staff_mori',    '森 一郎',   'ichiro.mori@example.com',  'staff',  crypt('demo-pass-mori',   gen_salt('bf', 8)), 'demo-staff-otp-key-mori-not-secret');

-- 架空の記事（3 は下書き、4 は削除済み、5 は従業員の操作の確認に使う）
INSERT INTO lab_articles (author_id, title, body, status, deleted_at) VALUES
  (1, 'サンプル区の秋祭りレポート', '東京都サンプル区の秋祭りの様子をまとめた公開記事です。', 'published', NULL),
  (1, '週末の料理メモ', '週末に作った煮物の手順を書いた公開記事です。', 'published', NULL),
  (1, '下書き：来月の連載の構成案', '公開前の下書きです。lab-marker-seed-draft-01 連絡先 090-0000-0031。', 'draft', NULL),
  (1, '削除済み：古い告知', '削除した告知の本文です。lab-marker-seed-deleted-02 連絡先 090-0000-0032。', 'published', now()),
  (1, '管理操作の確認用の記事', '従業員による公開状態の変更を確かめるための公開記事です。', 'published', NULL);

-- 検索用の索引を作る（公開中で削除されていない記事だけ）
INSERT INTO lab_search_documents (article_id, title, body)
SELECT article_id, title, body FROM lab_articles WHERE status = 'published' AND deleted_at IS NULL;
