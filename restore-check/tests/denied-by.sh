#!/usr/bin/env bash
# denied_by (hack/denied-by.sh) against the real answers of mc seen in the kind run, and against answers that must NOT count.
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd); . "$HERE/hack/denied-by.sh"
fail=0
want() { # <name> <expected: code|message|text|no> <json>
  local got; got=$(denied_by "$3") && : || got=no
  [ "$got" = "$2" ] && echo "ok   $1" || { echo "FAIL $1 (want $2, got $got)"; fail=1; }
}
want "the delete refusal of the kind run (cause.message Access Denied., no code)" message '{"status":"error","error":{"message":"Failed to remove `a/bkt/pre/audit/c1/c2/metadata.json`.","cause":{"message":"Access Denied.","error":{}},"type":"error"}}'
want "a refusal with the S3 code" code '{"status":"error","error":{"message":"Unable to make bucket `a/other`.","cause":{"message":"Access Denied.","error":{"Code":"AccessDenied","Message":"Access Denied."}},"type":"error"}}'
want "mc's sentence followed by the path (the real PutObject answer), in the shape of the delete answer" text '{"status":"error","error":{"message":"Failed to copy `/etc/hosts`.","cause":{"message":"Insufficient permissions to access this path `http://minio.store:9000/bkt/pre/audit/c1/written-by-the-read-only-key`.","error":{}},"type":"error"}}'
want "the same with the 'Unable to write' prefix in one message" text '{"status":"error","error":{"message":"Unable to write to one or more targets. Insufficient permissions to access this path `http://minio.store:9000/bkt/x`.","type":"error"}}'
want "the sentence somewhere inside another message is not a refusal" no '{"status":"error","error":{"message":"Failed: the log says Insufficient permissions to access this path","cause":{"message":"timeout","error":{}}}}'
want "the sentence with a Code that is not AccessDenied is not a refusal" no '{"status":"error","error":{"message":"x","cause":{"message":"Insufficient permissions to access this path `p`.","error":{"Code":"InternalError"}}}}'
want "the sentence outside any JSON field is not a refusal" no 'Insufficient permissions to access this path `http://minio.store:9000/bkt/x`.'
want "a connection error is not a refusal" no '{"status":"error","error":{"message":"Unable to list.","cause":{"message":"Get \"http://minio.store:9000/\": dial tcp 10.0.0.1:9000: connect: connection refused","error":{}},"type":"error"}}'
want "a timeout is not a refusal" no '{"status":"error","error":{"message":"Failed to remove.","cause":{"message":"context deadline exceeded","error":{}},"type":"error"}}'
want "a missing bucket is not a refusal" no '{"status":"error","error":{"message":"x","cause":{"message":"The specified bucket does not exist","error":{"Code":"NoSuchBucket"}}}}'
want "a pod error text is not a refusal" no 'pod store/mc10 terminated (Error)'
want "empty output is not a refusal" no ''
want "the words in free text alone are not a refusal" no 'Access Denied.'
want "a success is not a refusal" no '{"status":"success","type":"file"}'
exit $fail
