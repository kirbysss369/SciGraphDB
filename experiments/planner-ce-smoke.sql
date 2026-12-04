-- PostgreSQL 18+. Use psql -X -v ON_ERROR_STOP=1 -f experiments/planner-ce-smoke.sql.
-- Run on a disposable database. Only temporary relations are created.
BEGIN;
SET LOCAL max_parallel_workers_per_gather = 0;
SET LOCAL jit = off;
SET LOCAL random_page_cost = 4;
SET LOCAL seq_page_cost = 1;

CREATE TEMP TABLE scigraph_ce_fixture (
    id integer PRIMARY KEY,
    qualifies boolean NOT NULL,
    score integer NOT NULL,
    payload text NOT NULL
) ON COMMIT DROP;
INSERT INTO scigraph_ce_fixture
SELECT i, i % 20 = 0, (i * 13) % 20000, repeat('x', 64)
FROM generate_series(1, 20000) AS g(i);
CREATE INDEX ON scigraph_ce_fixture (qualifies);
CREATE INDEX ON scigraph_ce_fixture (score);
ANALYZE scigraph_ce_fixture;

CREATE TEMP TABLE scigraph_ce_results (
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
                                WHERE qualifies ORDER BY score LIMIT 20';
    temp_schema text;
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
        IF abs(estimate - target) > greatest(1, target * 0.01) THEN
            RAISE EXCEPTION 'Scenario %: estimates %, expected %', scenario_name, estimate, target;
        END IF;
        INSERT INTO pg_temp.scigraph_ce_results VALUES (
            scenario_name, target, true_rows, estimate,
            log(10::numeric, estimate::numeric / true_rows)::double precision,
            scan->>'Node Type', scan->>'Index Name', plan
        );
    END LOOP;
END $$;

SELECT scenario, target_rows, true_rows, estimated_rows, signed_log10_error, scan_type, index_name
FROM pg_temp.scigraph_ce_results ORDER BY target_rows;
ROLLBACK;
