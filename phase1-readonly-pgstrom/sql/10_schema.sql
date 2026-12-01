-- Schema + deterministic generator. Idempotent on an empty database.
-- Same inputs => identical rows on every machine and in both instances.

CREATE TABLE api_logs (
    id           bigint      NOT NULL,
    ts           timestamptz NOT NULL,
    service_id   int         NOT NULL,
    endpoint_id  int         NOT NULL,
    method_id    smallint    NOT NULL,   -- 0 GET 1 POST 2 PUT 3 DELETE 4 PATCH
    status_code  int         NOT NULL,
    latency_ms   int         NOT NULL,
    bytes_out    int         NOT NULL,
    user_id      bigint      NOT NULL,
    region_id    smallint    NOT NULL,
    path         text        NOT NULL,
    proc_status  smallint    NOT NULL DEFAULT 0,
    proc_version int         NOT NULL DEFAULT 0
);

CREATE TABLE services  (service_id  int PRIMARY KEY, name text NOT NULL, tier smallint NOT NULL);
CREATE TABLE endpoints (endpoint_id int PRIMARY KEY, service_id int NOT NULL, name text NOT NULL, group_id int NOT NULL);

INSERT INTO services
SELECT s, 'svc-' || lpad(s::text, 2, '0'), (s % 3)::smallint FROM generate_series(0, 63) s;
INSERT INTO endpoints
SELECT e, e / 8, 'ep-' || e, e % 40 FROM generate_series(0, 511) e;

-- Deterministic pseudo-random: hash of (row id, salt). No random(), so results do
-- not depend on parallelism or execution order.
CREATE FUNCTION h(i bigint, salt bigint, m int) RETURNS int
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS
$$ SELECT ((hashint8extended(i, salt) & 2147483647) % m)::int $$;

-- Row i of p_total, spread over a 30-day window starting 2026-01-01 UTC.
-- Skew: service ids are quadratic-skewed, latency is heavy-tailed, ~1% 5xx.
CREATE FUNCTION gen_api_logs(p_from bigint, p_to bigint, p_total bigint)
RETURNS SETOF api_logs LANGUAGE sql IMMUTABLE PARALLEL SAFE AS
$$
SELECT i,
       timestamptz '2026-01-01 00:00:00+00'
         + make_interval(secs => i::float8 / p_total * 2592000 + h(i, 1, 1000) / 1000.0),
       svc,
       svc * 8 + h(i, 3, 8),
       (CASE WHEN m < 700 THEN 0 WHEN m < 880 THEN 1 WHEN m < 940 THEN 2 WHEN m < 970 THEN 3 ELSE 4 END)::smallint,
       st,
       (3 + power(h(i, 5, 1000000) / 1e6::float8, 4) * 1500)::int + CASE WHEN st >= 500 THEN 400 ELSE 0 END,
       h(i, 6, 65536),
       h(i, 7, 2000000) + 1,
       h(i, 8, 8)::smallint,
       '/api/v1/s' || svc || '/e' || (svc * 8 + h(i, 3, 8)) || '/' || h(i, 9, 100000),
       0::smallint,
       0
FROM (
    SELECT i,
           floor(64 * power(h(i, 2, 1000000) / 1e6::float8, 2))::int AS svc,
           h(i, 4, 1000) AS m,
           CASE WHEN r < 8600 THEN 200 WHEN r < 8900 THEN 201 WHEN r < 9200 THEN 304
                WHEN r < 9450 THEN 400 WHEN r < 9550 THEN 401 WHEN r < 9750 THEN 404
                WHEN r < 9800 THEN 429 WHEN r < 9900 THEN 500 WHEN r < 9960 THEN 502
                ELSE 503 END AS st
    FROM (SELECT g AS i, h(g, 10, 10000) AS r FROM generate_series(p_from, p_to) g) a
) b
$$;
