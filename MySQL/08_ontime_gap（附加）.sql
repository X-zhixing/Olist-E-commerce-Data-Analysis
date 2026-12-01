-- =============================================================
-- 07_ontime_gap.sql
-- 第二层拆解：跨州「准时件」为什么仍比同州差 1.4pp？
--
-- 上一层结论：差评率差 3.84pp = 延迟率更高（1.70pp）+ 同状态下体验更差（2.15pp）。
-- 这一层只盯「准时件」，把第二个 2.15pp 继续拆：是品类结构、卖家质量，
-- 还是「准时但绝对时长更长」？
--
-- 方法：在准时件内按配送时长分箱，再做一次 Kitagawa 分解。
-- =============================================================

DROP TEMPORARY TABLE IF EXISTS tmp_ontime;

CREATE TEMPORARY TABLE tmp_ontime AS
SELECT
    o.order_id,
    DATEDIFF(o.order_delivered_customer_date, o.order_purchase_timestamp) AS days,
    CASE
        WHEN DATEDIFF(o.order_delivered_customer_date, o.order_purchase_timestamp) <= 3  THEN '1. 0-3天'
        WHEN DATEDIFF(o.order_delivered_customer_date, o.order_purchase_timestamp) <= 7  THEN '2. 4-7天'
        WHEN DATEDIFF(o.order_delivered_customer_date, o.order_purchase_timestamp) <= 14 THEN '3. 8-14天'
        WHEN DATEDIFF(o.order_delivered_customer_date, o.order_purchase_timestamp) <= 21 THEN '4. 15-21天'
        WHEN DATEDIFF(o.order_delivered_customer_date, o.order_purchase_timestamp) <= 30 THEN '5. 22-30天'
        ELSE '6. 31天+'
    END                                                                  AS day_bin,
    lr.review_score,
    MAX(CASE WHEN s.seller_state <> c.customer_state THEN 1 ELSE 0 END)   AS is_cross,
    MAX(s.seller_state)                                                   AS seller_state,
    c.customer_state
FROM orders o
JOIN customers c    ON c.customer_id = o.customer_id
JOIN order_items oi ON oi.order_id   = o.order_id
JOIN sellers s      ON s.seller_id   = oi.seller_id
LEFT JOIN (
    SELECT order_id, review_score
    FROM (
        SELECT order_id, review_score,
               ROW_NUMBER() OVER (PARTITION BY order_id
                                  ORDER BY review_creation_date DESC,
                                           review_answer_timestamp DESC,
                                           review_id DESC) AS rn
        FROM reviews
    ) t
    WHERE rn = 1
) lr ON lr.order_id = o.order_id
WHERE o.order_status = 'delivered'
  AND o.order_delivered_customer_date IS NOT NULL
  AND o.order_estimated_delivery_date IS NOT NULL
  -- 只保留准时件
  AND DATE(o.order_delivered_customer_date) <= DATE(o.order_estimated_delivery_date)
GROUP BY o.order_id, days, day_bin, lr.review_score, c.customer_state;


-- -------------------------------------------------------------
-- ① 准时件内：同州 vs 跨州
-- -------------------------------------------------------------
SELECT
    CASE WHEN is_cross = 1 THEN '跨州' ELSE '同州' END  AS 类型,
    COUNT(*)                                            AS 订单数,
    ROUND(AVG(review_score), 2)                         AS 平均评分,
    ROUND(SUM(CASE WHEN review_score <= 2 THEN 1 ELSE 0 END)
          / NULLIF(COUNT(review_score), 0) * 100, 2)    AS 差评率,
    ROUND(AVG(days), 1)                                 AS 平均配送天数
FROM tmp_ontime
GROUP BY is_cross
ORDER BY 类型 DESC;


-- -------------------------------------------------------------
-- ② 按配送时长分箱：同一时长下谁更差？
-- -------------------------------------------------------------
SELECT
    day_bin                                                                  AS 配送时长,
    SUM(CASE WHEN is_cross = 0 THEN 1 ELSE 0 END)                            AS 同州订单,
    ROUND(SUM(CASE WHEN is_cross = 0 AND review_score <= 2 THEN 1 ELSE 0 END)
          / NULLIF(SUM(CASE WHEN is_cross = 0 AND review_score IS NOT NULL THEN 1 ELSE 0 END), 0) * 100, 2)
                                                                             AS 同州差评率,
    SUM(CASE WHEN is_cross = 1 THEN 1 ELSE 0 END)                            AS 跨州订单,
    ROUND(SUM(CASE WHEN is_cross = 1 AND review_score <= 2 THEN 1 ELSE 0 END)
          / NULLIF(SUM(CASE WHEN is_cross = 1 AND review_score IS NOT NULL THEN 1 ELSE 0 END), 0) * 100, 2)
                                                                             AS 跨州差评率
FROM tmp_ontime
GROUP BY day_bin
ORDER BY day_bin;


-- -------------------------------------------------------------
-- ③ 准时件差距的 Kitagawa 分解（维度 = 配送时长）
-- -------------------------------------------------------------
WITH agg AS (
    SELECT
        day_bin,
        SUM(CASE WHEN is_cross = 0 THEN 1 ELSE 0 END)                              AS n0,
        SUM(CASE WHEN is_cross = 0 AND review_score <= 2 THEN 1 ELSE 0 END)        AS b0,
        SUM(CASE WHEN is_cross = 0 AND review_score IS NOT NULL THEN 1 ELSE 0 END) AS r0,
        SUM(CASE WHEN is_cross = 1 THEN 1 ELSE 0 END)                              AS n1,
        SUM(CASE WHEN is_cross = 1 AND review_score <= 2 THEN 1 ELSE 0 END)        AS b1,
        SUM(CASE WHEN is_cross = 1 AND review_score IS NOT NULL THEN 1 ELSE 0 END) AS r1
    FROM tmp_ontime
    GROUP BY day_bin
),
share AS (
    SELECT
        day_bin,
#         n0 / SUM(n0) OVER () AS w0,
#         n1 / SUM(n1) OVER () AS w1,
        r0 / SUM(r0) OVER () AS w0,
        r1 / SUM(r1) OVER () AS w1,
        b0 / NULLIF(r0, 0)   AS p0,
        b1 / NULLIF(r1, 0)   AS p1
    FROM agg
)
SELECT
    ROUND(SUM((w1 - w0) * (p1 + p0) / 2) * 100, 2)                              AS 结构效应_pp,
    ROUND(SUM((p1 - p0) * (w1 + w0) / 2) * 100, 2)                              AS 率效应_pp,
    ROUND(SUM((w1 - w0) * (p1 + p0) / 2 + (p1 - p0) * (w1 + w0) / 2) * 100, 2)  AS 准时件总差异_pp
FROM share;


-- -------------------------------------------------------------
-- ④ 具体链路（卖家州 → 客户州，仅准时件，≥500 单）
-- -------------------------------------------------------------
SELECT
    CONCAT(seller_state, ' → ', customer_state)  AS 链路,
    COUNT(*)                                     AS 订单数,
    ROUND(AVG(days), 1)                          AS 平均配送天数,
    ROUND(SUM(CASE WHEN review_score <= 2 THEN 1 ELSE 0 END)
          / NULLIF(COUNT(review_score), 0) * 100, 2) AS 差评率
FROM tmp_ontime
WHERE is_cross = 1
GROUP BY seller_state, customer_state
HAVING COUNT(*) >= 500
ORDER BY 差评率 DESC;
