"""記事の検索用索引と検索。索引は lab_search_documents、検索は検索用ロール lab_search で読む。"""
import common


def sync_article(conn, article_id: int) -> None:
    """記事を作成・更新・削除したときに呼ぶ。記事の本文を索引へ書き写す。"""
    row = conn.execute(
        "SELECT article_id, title, body FROM lab_articles WHERE article_id = %s", (article_id,)
    ).fetchone()
    if not row:
        return
    conn.execute(
        """
        INSERT INTO lab_search_documents (article_id, title, body, indexed_at)
        VALUES (%s, %s, %s, now())
        ON CONFLICT (article_id) DO UPDATE SET title = EXCLUDED.title, body = EXCLUDED.body, indexed_at = now()
        """,
        (row["article_id"], row["title"], row["body"]),
    )


def _like_pattern(q: str) -> str:
    return "%" + q.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_") + "%"


def search(q: str) -> list[dict]:
    pat = _like_pattern(q)
    with common.search_conn() as conn:
        return conn.execute(
            """
            SELECT article_id, title, left(body, 160) AS snippet FROM lab_search_documents
             WHERE title ILIKE %s OR body ILIKE %s ORDER BY article_id LIMIT 20
            """,
            (pat, pat),
        ).fetchall()
