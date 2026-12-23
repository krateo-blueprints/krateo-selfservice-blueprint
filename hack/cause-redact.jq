# redact: begin
def redact:
  ((. // "") | tostring | gsub("[\\x00-\\x1f\\x7f]+"; " ") | gsub("://[^/\\s@]+@"; "://***@")) as $t
  | ([$t | match("(invalid|unsupported|duplicate) value:|cannot unmarshal|\\bpatch:|unable to decode|conflict[^{]*\\{"; "i")] | .[0]) as $m
  | (if $m == null then $t
     else (($t[:$m.offset] | sub("[\\s:,;-]+$"; "")) + " (rejected value not shown)") end)
  | sub("^ "; "")
  | sub("\\{.*$"; " (rejected value not shown)") | gsub("[A-Za-z0-9+/=]{41,}"; "(rejected value not shown)");
# redact: end
