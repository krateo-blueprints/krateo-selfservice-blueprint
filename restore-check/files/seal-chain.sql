-- The seal-chain check of krateo-audit-worm (its verify-chain.sql), run by restore-check on the RESTORED tables. Vendored unmodified except that the
-- two table names are the placeholders __SEAL__ and __WORM__ (restore-check.sh fills them from the set's sealChain values). One line out, split on |:
-- seals | head seq | head hash | last window end | problem count | up to 50 problems. See files/VENDORED for the source and its checksum.
WITH
    seals AS
    (
        SELECT
            seal_seq, window_start, window_end, segment_hash, prev_seal_hash, seal_hash,
            row_number() OVER w AS position,
            lagInFrame(seal_hash, 1, lower(hex(SHA256('krateo-audit-genesis')))) OVER w AS expected_prev,
            lagInFrame(window_end, 1, toDateTime64('1970-01-01 00:00:00', 9)) OVER w AS expected_start
        FROM __SEAL__
        WINDOW w AS (ORDER BY seal_seq ASC ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)
    ),
    segments AS
    (
        SELECT s.seal_seq AS seal_seq, arrayStringConcat(arraySort(groupArray(w.row_hash)), '') AS row_hashes
        FROM (SELECT 0 AS k, ingested_at, row_hash FROM __WORM__) AS w
        ASOF INNER JOIN (SELECT 0 AS k, seal_seq, window_start, window_end FROM __SEAL__) AS s
            ON w.k = s.k AND w.ingested_at > s.window_start
        WHERE w.ingested_at <= s.window_end
        GROUP BY s.seal_seq
    ),
    checked AS
    (
        SELECT
            seal_seq, window_end,
            if(match(seal_hash, '^[0-9a-f]{64}$'), seal_hash, '') AS clean_hash,
            lower(hex(SHA256(row_hashes))) AS segment,
            arrayFilter(x -> x != '', [
                if(seal_seq != position, concat(toString(seal_seq), ':sequence'), ''),
                if(window_start != expected_start OR window_end < window_start, concat(toString(seal_seq), ':window'), ''),
                if(clean_hash = '', concat(toString(seal_seq), ':hash'), ''),
                if(segment != segment_hash, concat(toString(seal_seq), ':segment'), ''),
                if(lower(hex(SHA256(concat(segment, prev_seal_hash)))) != seal_hash, concat(toString(seal_seq), ':seal'), ''),
                if(prev_seal_hash != expected_prev, concat(toString(seal_seq), ':linkage'), '')
            ]) AS problems
        FROM seals LEFT JOIN segments USING (seal_seq)
        ORDER BY seal_seq
    )
SELECT concat(
    toString(count()), '|',
    toString(max(seal_seq)), '|',
    argMax(clean_hash, seal_seq), '|',
    toString(argMax(window_end, seal_seq)), '|',
    toString(length(arrayFlatten(groupArray(problems)))), '|',
    arrayStringConcat(arraySlice(arrayFlatten(groupArray(problems)), 1, 50), ' '))
FROM checked
FORMAT TSVRaw;
