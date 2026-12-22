# Did the store refuse for lack of permission? Read from the FIELDS of mc's --json error, never from free text.
# Prints "code", "message" or "text" and returns 0 when it did; returns 1 for anything else (a connection error, a timeout, a missing pod).
#   code     error.cause.error.Code (or any Code) is "AccessDenied"           (S3's own error code)
#   message  no code anywhere, and error.cause.message is exactly "Access Denied."   (S3's standard message for AccessDenied)
#   text     no code anywhere, and error.cause.message or error.message STARTS with mc's sentence "Insufficient permissions to access this path"
#            (mc follows it with the path; for a write it may put "Unable to write to one or more targets." before it), in those fields only
denied_by() { # <mc --json output>
  local j=$1
  if jq -e -s '[.[] | .. | objects | .Code? // empty] | any(. == "AccessDenied")' <<<"$j" >/dev/null 2>&1; then echo code; return 0; fi
  jq -e -s '[.[] | .. | objects | .Code? // empty] | length == 0' <<<"$j" >/dev/null 2>&1 || return 1
  if jq -e -s 'any(.[]; .error.cause.message == "Access Denied.")' <<<"$j" >/dev/null 2>&1; then echo message; return 0; fi
  if jq -e -s 'any(.[]; [.error.cause.message?, .error.message?] | any(type == "string" and test("^(Unable to write to one or more targets\\. )?Insufficient permissions to access this path( |$)")))' <<<"$j" >/dev/null 2>&1; then echo text; return 0; fi
  return 1
}
