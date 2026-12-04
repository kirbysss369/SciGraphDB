-- PostgreSQL 18+ with pgvector 0.8.6+ installed on the server.
-- psql -X -v ON_ERROR_STOP=1 -d YOUR_DISPOSABLE_DB -f experiments/planner-ce-pgvector.sql
-- Changes are rolled back; the fixture and its indexes are temporary.
-- The layouts contain one ANN index at a time: this tests filter-first versus
-- ANN-first, not a simultaneous choice between HNSW and IVFFlat.
BEGIN;
CREATE EXTENSION IF NOT EXISTS vector;
SET LOCAL max_parallel_workers_per_gather = 0;
SET LOCAL jit = off;
SET LOCAL random_page_cost = 4;
SET LOCAL seq_page_cost = 1;

CREATE TEMP TABLE scigraph_ce_fixture (
    id integer PRIMARY KEY,
    qualifies boolean NOT NULL,
    embedding vector(3) NOT NULL,
    payload text NOT NULL
) ON COMMIT DROP;
INSERT INTO scigraph_ce_fixture
SELECT i, i % 20 = 0, ARRAY[1::real, cos(i * 0.937)::real, sin(i * 0.937)::real]::vector, repeat('x', 64)
FROM generate_series(1, 20000) AS g(i);
CREATE INDEX ON scigraph_ce_fixture (qualifies);
ANALYZE scigraph_ce_fixture;

CREATE TEMP TABLE scigraph_ce_results (
    layout text,
    scenario text,
    target_rows integer,
    true_rows integer,
    estimated_rows integer,
    signed_log10_error double precision,
    scan_type text,
    index_name text,
    explain_plan jsonb
) ON COMMIT DROP;

DO $$
DECLARE
    stable_sql constant text := 'SELECT id, payload FROM pg_temp.scigraph_ce_fixture
                                WHERE qualifies ORDER BY embedding <=> ''[1, 0.18, 0.91]''::vector LIMIT 20';
    temp_schema text;
    method text;
    scenario_name text;
    factor numeric;
    fraction numeric;
    total_rows integer;
    true_rows integer;
    target integer;
    plan jsonb;
    scan jsonb;
    estimate integer;
BEGIN
    IF current_setting('server_version_num')::integer < 180000 THEN
        RAISE EXCEPTION 'This smoke test requires PostgreSQL 18+';
    END IF;
    SELECT nspname INTO STRICT temp_schema
    FROM pg_namespace WHERE oid = pg_my_temp_schema();
    SELECT count(*), count(*) FILTER (WHERE qualifies)
    INTO total_rows, true_rows FROM pg_temp.scigraph_ce_fixture;
    IF total_rows <> 20000 OR true_rows <> 1000 THEN
        RAISE EXCEPTION 'Unexpected fixture cardinality: % of % qualify', true_rows, total_rows;
    END IF;

    FOREACH method IN ARRAY ARRAY['hnsw', 'ivfflat'] LOOP
        IF method = 'hnsw' THEN
            CREATE INDEX scigraph_ce_ann_idx ON pg_temp.scigraph_ce_fixture
                USING hnsw (embedding vector_cosine_ops);
            PERFORM set_config('hnsw.ef_search', '80', true);
            PERFORM set_config('hnsw.iterative_scan', 'strict_order', true);
        ELSE
            CREATE INDEX scigraph_ce_ann_idx ON pg_temp.scigraph_ce_fixture
                USING ivfflat (embedding vector_cosine_ops) WITH (lists = 20);
            PERFORM set_config('ivfflat.probes', '1', true);
            PERFORM set_config('ivfflat.max_probes', '20', true);
            PERFORM set_config('ivfflat.iterative_scan', 'relaxed_order', true);
        END IF;

        FOR scenario_name, factor IN
            SELECT * FROM (VALUES ('under', 0.1::numeric), ('correct', 1::numeric), ('over', 10::numeric)) AS v(label, f)
        LOOP
            target := round(true_rows * factor);
            fraction := target::numeric / total_rows;
            PERFORM pg_catalog.pg_clear_attribute_stats(temp_schema, 'scigraph_ce_fixture', 'qualifies', false);
            IF NOT pg_catalog.pg_restore_attribute_stats(
                'schemaname', temp_schema, 'relname', 'scigraph_ce_fixture'::text,
                'attname', 'qualifies'::text, 'inherited', false,
                'null_frac', 0::real, 'avg_width', 1::integer, 'n_distinct', 2::real,
                'most_common_vals', '{t,f}'::text,
                'most_common_freqs', ARRAY[fraction::real, (1 - fraction)::real]
            ) THEN
                RAISE EXCEPTION 'Could not restore statistics for %', scenario_name;
            END IF;

            EXECUTE 'EXPLAIN (FORMAT JSON) ' || stable_sql INTO plan;
            WITH RECURSIVE nodes(node) AS (
                VALUES (plan->0->'Plan')
                UNION ALL
                SELECT child FROM nodes CROSS JOIN LATERAL
                    jsonb_array_elements(coalesce(node->'Plans', '[]'::jsonb)) AS child
            )
            SELECT node INTO STRICT scan FROM nodes
            WHERE node->>'Relation Name' = 'scigraph_ce_fixture';
            estimate := (scan->>'Plan Rows')::integer;
            IF estimate IS NULL OR abs(estimate - target) > greatest(1, target * 0.01) THEN
                RAISE EXCEPTION 'Layout %, scenario %: estimated %, expected %', method, scenario_name, estimate, target;
            END IF;
            INSERT INTO pg_temp.scigraph_ce_results VALUES (
                method, scenario_name, target, true_rows, estimate,
                log(10::numeric, estimate::numeric / true_rows)::double precision,
                scan->>'Node Type', scan->>'Index Name', plan
            );
        END LOOP;
        DROP INDEX pg_temp.scigraph_ce_ann_idx;
    END LOOP;
END $$;

SELECT current_setting('server_version') AS postgres_version,
       (SELECT extversion FROM pg_extension WHERE extname = 'vector') AS pgvector_version;
SELECT layout, scenario, target_rows, true_rows, estimated_rows, signed_log10_error,
       scan_type, index_name
FROM pg_temp.scigraph_ce_results ORDER BY layout, target_rows;
-- To inspect full planner JSON, SELECT explain_plan from scigraph_ce_results here.
ROLLBACK;
