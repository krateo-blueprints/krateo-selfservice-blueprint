-- Every row of the restored WORM table must still hash to the row_hash stamped at ingestion (krateo-audit-worm's verify.sh, the `rows:` check; the
-- hash expression is its helper krateo-audit-worm.rowHash). The segment check only re-hashes the stored row_hash values, so without this an edited
-- row would verify clean.
SELECT countIf(row_hash != lower(hex(SHA256(concat(toString(Timestamp), '|', TraceId, '|', SpanId, '|', toString(SeverityText), '|', toString(ServiceName), '|', Body, '|', toString(mapSort(ResourceAttributes)), '|', toString(mapSort(LogAttributes))))))) FROM __WORM__ FORMAT TSVRaw;
