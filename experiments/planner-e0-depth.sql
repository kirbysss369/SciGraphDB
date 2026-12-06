-- Exact post-filter depth D_K for screening E0 query candidates, not alpha-hardness.
-- Use a pinned ml.query vector and the same cutoff and K for every candidate:
-- psql -X -v ON_ERROR_STOP=1 -qAt -v year=2020 -v k=10 \
--   -v query_vector="$(jq -c .embedding query.json)" -f experiments/planner-e0-depth.sql
-- Review the reported matched_count before using a cutoff for 10x CE.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL statement_timeout = '5min';

WITH input AS (
    SELECT :'query_vector'::public.vector(384) AS q,
           :'year'::integer AS cutoff_year, :'k'::integer AS k
),
distances AS MATERIALIZED (
    SELECT p.id, p.openalex_id, p.publication_year >= i.cutoff_year AS matches,
           p.embedding OPERATOR(public.<=>) i.q AS distance
    FROM public.papers AS p CROSS JOIN input AS i
    WHERE i.k BETWEEN 1 AND 100 AND i.cutoff_year BETWEEN 1 AND 2100
      AND public.vector_norm(i.q) > 0
      AND p.embedding IS NOT NULL AND public.vector_norm(p.embedding) > 0
      AND p.embedding_model = 'sentence-transformers/all-MiniLM-L6-v2'
      AND p.embedding_revision = '1110a243fdf4706b3f48f1d95db1a4f5529b4d41'
      AND p.embedding_text_version = 'title-abstract-v1'
),
top_k AS MATERIALIZED (
    SELECT id, openalex_id, distance
    FROM distances WHERE matches
    ORDER BY distance, id
    LIMIT (SELECT greatest(k, 0) FROM input)
),
boundary AS (
    SELECT id, distance FROM top_k ORDER BY distance DESC, id DESC LIMIT 1
),
totals AS (
    SELECT count(*) AS eligible_count, count(*) FILTER (WHERE matches) AS matched_count
    FROM distances
),
rank_depth AS (
    SELECT count(*) AS depth
    FROM distances AS d CROSS JOIN boundary AS b
    WHERE (d.distance, d.id) <= (b.distance, b.id)
)
SELECT jsonb_build_object(
    'status', CASE
        WHEN i.k NOT BETWEEN 1 AND 100 OR i.cutoff_year NOT BETWEEN 1 AND 2100
            OR public.vector_norm(i.q) = 0 THEN 'invalid_input'
        WHEN n.matched_count < i.k THEN 'insufficient_matches'
        ELSE 'ok'
    END,
    'cutoff_year', i.cutoff_year,
    'k', i.k,
    'eligible_count', n.eligible_count,
    'matched_count', n.matched_count,
    'selectivity', n.matched_count::numeric / nullif(n.eligible_count, 0),
    'depth_k', CASE WHEN n.matched_count >= i.k AND i.k > 0 THEN r.depth END,
    'ground_truth_openalex_ids',
        coalesce((SELECT jsonb_agg(openalex_id ORDER BY distance, id) FROM top_k), '[]'::jsonb)
)
FROM input AS i CROSS JOIN totals AS n CROSS JOIN rank_depth AS r;
ROLLBACK;
